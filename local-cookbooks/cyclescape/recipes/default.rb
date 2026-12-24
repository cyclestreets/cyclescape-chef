#
# Cookbook Name:: cyclescape
# Recipe:: default
#
# Copyright 2015, Cyclestreets Ltd

ENV["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
include_recipe 'apt'
include_recipe 'apt::unattended-upgrades'

# unattended-upgrades never empties /var/cache/apt/archives on its own
file '/etc/apt/apt.conf.d/52clean' do
  content "APT::Periodic::CleanInterval \"7\";\n"
end

# Chef changes some packages' config files (e.g. ImageMagick's policy.xml); without this
# unattended-upgrades skips those packages instead of asking, so they miss security updates
file '/etc/apt/apt.conf.d/53keep-local-conffiles' do
  content "Dpkg::Options { \"--force-confdef\"; \"--force-confold\"; };\n"
end

# Swap for low-memory machines (e.g. staging) so builds during chef runs don't thrash
swap_file '/swapfile' do
  size node['cyclescape']['swap_size_mb']
  only_if { node['cyclescape']['swap_size_mb'] > 0 }
end

include_recipe 'ssl'
include_recipe 'apache2'
include_recipe 'postgres'

# Java for Solr. OpenJDK 8 is in Ubuntu's own archive, so no PPA (the old java
# cookbook added one with apt-key, which Ubuntu 26.04 no longer has)
package 'openjdk-8-jdk-headless'

file '/etc/apt/sources.list.d/openjdk-r-ppa.list' do
  action :delete
end

# https://github.com/phusion/passenger/issues/2397
cookbook_file "/usr/lib/tmpfiles.d/passenger.conf" do
  source "name_too_long_passenger.conf"
end
directory "/var/run/passenger-instreg"

cookbook_file "/etc/gemrc" do
  action :create_if_missing
  source "gemrc"
  mode   "0644"
end

include_recipe 'ruby_build'

ruby_build_ruby node["cyclescape"]["ruby_version"]

# Everything uses Ruby through /usr/local/ruby/current, so upgrading is one link change
link '/usr/local/ruby/current' do
  to "/usr/local/ruby/#{node['cyclescape']['ruby_version']}"
end

%w(ruby gem bundle bundler rake irb erb).each do |bin|
  link "#{node['cyclescape']['ruby_dir']}#{bin}" do
    to "/usr/local/ruby/current/bin/#{bin}"
  end
end

# ONE-OFF (remove once every server has run it): the old recipe linked every
# command in a versioned Ruby's bin, e.g. passenger-status, which hides /usr/sbin
execute 'remove links into versioned Ruby bins' do
  command "find /usr/local/sbin -lname '/usr/local/ruby/[0-9]*' -delete"
  only_if "find /usr/local/sbin -lname '/usr/local/ruby/[0-9]*' | grep -q ."
end

# Passenger from Phusion's APT repository
# https://www.phusionpassenger.com/docs/advanced_guides/install_and_upgrade/apache/install/oss/noble.html
package %w(curl gnupg)

execute 'add Phusion APT key' do
  command 'curl -fsSL https://oss-binaries.phusionpassenger.com/auto-software-signing-gpg-key-2025.txt | gpg --dearmor -o /etc/apt/trusted.gpg.d/phusion.gpg'
  creates '/etc/apt/trusted.gpg.d/phusion.gpg'
end

apt_repository 'passenger' do
  uri 'https://oss-binaries.phusionpassenger.com/apt/passenger'
  distribution node['lsb']['codename']
  components ['main']
end

# Remove the config left by the old passenger_apache2 cookbook (a gem install),
# so the package installs its own
%w(load conf).each do |ext|
  file "/etc/apache2/mods-available/passenger.#{ext}" do
    action :delete
    not_if 'dpkg -s libapache2-mod-passenger'
  end
end

package 'libapache2-mod-passenger' do
  notifies :restart, 'service[apache2]'
end

execute 'a2enmod passenger' do
  creates '/etc/apache2/mods-enabled/passenger.load'
  notifies :restart, 'service[apache2]'
end

# Passenger runs the app inside Apache's systemd service, which Ubuntu 26.04 hardens.
# FFI gems (sassc) need writable+executable memory, and Passenger builds its native
# extension in the app user's home
directory '/etc/systemd/system/apache2.service.d'

file '/etc/systemd/system/apache2.service.d/passenger.conf' do
  content "[Service]\nMemoryDenyWriteExecute=no\nReadWritePaths=-/home/cyclescape\n"
  notifies :run, 'execute[systemctl daemon-reload for apache2]', :immediately
  notifies :restart, 'service[apache2]'
end

execute 'systemctl daemon-reload for apache2' do
  command 'systemctl daemon-reload'
  action :nothing
end

node.default['exim4']['smarthost_server'] = data_bag_item("secrets", "mailbox")["relayhost"]
node.default['exim4']['mailname'] = 'cyclescape.org'
node.default['exim4']['readhost'] = 'cyclescape.org'

include_recipe 'exim4-light'
file '/etc/exim4/exim4.conf.localmacros' do
  content 'MAIN_TLS_ENABLE = no'
  mode '0644'
  owner 'root'
  group 'root'
end

include_recipe 'cyclescape-user'
include_recipe 'cyclescape-backups'
include_recipe 'ufw'
include_recipe 'munin-plugins-rails'
include_recipe 'nodejs'

deploy_dir = '/var/www/cyclescape'
shared_dir = File.join(deploy_dir, 'shared')
node.default['letsencrypt']['error_email'] = data_bag_item("secrets", "i18n")["error_email"]
node.default['letsencrypt']['domain_names'] = [node['cyclescape']['server_name']]
node.default['letsencrypt']['domain_names_and_passwords'] = [data_bag_item('secrets', 'dns')["domain_name"] => data_bag_item('secrets', 'dns')["dns_api_password"]]
node.default['letsencrypt']['working_dir'] = shared_dir

# Geos dev package for RGeo gem
package 'libgeos-dev'
package 'apache2-utils'

# Redis server for queueing and caching
package 'redis-server'

# Cap memory. volatile-lru only evicts keys with a TTL (the Rails cache in db1),
# never the Resque queues. CONFIG REWRITE persists the settings to redis.conf.
execute 'limit redis memory' do
  command "redis-cli CONFIG SET maxmemory #{node['cyclescape']['redis_maxmemory']} && " \
          "redis-cli CONFIG SET maxmemory-policy volatile-lru && " \
          "redis-cli CONFIG REWRITE"
end

# Imagemagick, for dragonfly to do image processing with convert
package 'imagemagick'

# The app only needs web image formats. Ubuntu ships ImageMagick 6; the -7 directory covers newer releases.
%w[/etc/ImageMagick-6 /etc/ImageMagick-7].each do |dir|
  cookbook_file "#{dir}/policy.xml" do
    source 'imagemagick-policy.xml'
    only_if { ::File.directory?(dir) }
  end
end

# not actually for the app, just for some other scripts we have
package 's-nail'

# git - useful when running testing the scripts with Vagrant. Normally
# installed manually in order to acquire the cookbooks, as per README
package 'git'

apache_module 'rewrite'
apache_module 'socache_shmcb'
apache_module 'ssl'
apache_module 'expires'
apache_module 'headers'

# Create the database user. For now, it's a superuser.
bash 'create cyclescape db user' do
  user 'postgres'
  group 'postgres'
  cwd '/var/lib/postgresql'
  code <<-EOH
    createuser cyclescape -s
  EOH
  not_if %q(test -n "`sudo -u postgres psql template1 -A -t -c '\du cyclescape'`") # Mmm, hacky
end

shared_dirs_to_copy = [ File.join('tmp', 'dragonfly'), File.join('solr', 'default', 'data'), File.join('solr', 'pid') ]

[
  deploy_dir, shared_dir, # recursive only sets the owner of the last directory, so list the parents the deploy writes to
  File.join(shared_dir, 'config', 'credentials'), File.join(shared_dir, 'log'), File.join(shared_dir, 'system'),
  *shared_dirs_to_copy.map { |sd| File.join(shared_dir, sd) }
].each do |dir|
  directory dir do
    owner 'cyclescape'
    group 'cyclescape'
    recursive true
  end
end

include_recipe 'letsencrypt'

template '/etc/logrotate.d/rails-cyclescape' do
  source 'rails-cyclescape.erb'
  variables(shared_dir: shared_dir)
end

schedule_bag = data_bag_item('secrets', 'i18n')
template deploy_dir + "/shared/config/schedule.yml" do
  source "schedule.yml.erb"
  owner 'cyclescape'
  group 'cyclescape'
  mode '0400'
  variables(
    error_email: schedule_bag["error_email"],
    home: schedule_bag["home"],
    path: schedule_bag["path"]
  )
end

deploy_branch = (node['cyclescape']['environment'] == 'staging') ? 'staging' : 'master'

# Saved in the release's .bundle/config, which Passenger and cron use too.
# Works with Bundler 2 and 4 (Bundler 4 dropped the install --deployment/--path/--without flags)
bundler_depot = "#{deploy_dir}/shared/bundle"
bundle_env = {
  'LC_ALL' => 'en_GB.UTF-8',
  'HOME' => bundler_depot,
  'BUNDLE_PATH' => bundler_depot
}
bundle_install = <<-EOS
  set -e
  bundle config set --local deployment true
  bundle config set --local path #{bundler_depot}
  bundle config set --local without '#{(%w(development test staging) - [node['cyclescape']['environment']]).join(' ')}'
  bundle install --quiet
EOS

deploy_revision deploy_dir do
  repo 'https://github.com/cyclestreets/cyclescape.git'
  revision deploy_branch
  symlink_before_migrate.clear
  user 'cyclescape'
  group 'cyclescape'
  before_migrate do
    current_release_directory = release_path
    shared_directory = new_resource.shared_path
    running_deploy_user = new_resource.user
    shared_config = new_resource.shared_path + '/config'
    gem_lock = File.join(release_path, "Gemfile.lock")

    # Install the bundler version used in the Gemfile.lock
    gem_package 'bundler' do
      gem_binary '/usr/local/ruby/current/bin/gem'
      action :install
      version "#{ File.file?(gem_lock) ? File.open(gem_lock).to_a.last.strip : '1.17.1' }"
    end

    # This must be called before any bundle execs
    bash 'Bundling the gems' do
      cwd current_release_directory
      user running_deploy_user
      environment bundle_env
      code bundle_install
    end

    # Stop any cron jobs from running during migration
    bash 'Clear crontab' do
      cwd current_release_directory
      user running_deploy_user
      code <<-EOH
        bundle exec whenever --clear-crontab cyclescape_app
      EOH
    end

    # The symlink_before_default does this, but annoyingly comes after before_migrate is called
    # That way, db:create fails. So do it manually instead...
    %w(schedule.yml).each do |config|
      link File.join(current_release_directory, "config", config) do
        to File.join(shared_config, config)
      end
    end

    template current_release_directory + "/config/credentials/#{node["cyclescape"]["environment"]}.key" do
      source 'api-key.erb'
      owner 'cyclescape'
      group 'cyclescape'
      mode '0400'
      variables(api_key: data_bag_item('secrets', "keys").fetch("credentials"))
    end

    # Things for the dragonfly gem
    directory current_release_directory + '/tmp' do
      action :create
      owner 'cyclescape'
      group 'cyclescape'
    end

    directory File.join(shared_directory, "node_modules") do
      action :create
      owner 'cyclescape'
      group 'cyclescape'
    end

    ["node_modules", *shared_dirs_to_copy].each do |dir|
      link File.join(current_release_directory, dir) do
        to File.join(shared_directory, dir)
      end
    end

    bash 'Create the database' do
      cwd current_release_directory
      user running_deploy_user
      environment 'RAILS_ENV' => node['cyclescape']['environment']
      code <<-EOH
        bundle exec rake db:create
      EOH
      not_if %q(test -n "`sudo -u postgres psql template1 -A -t -c '\l' | grep cyclescape_production`")
    end

    bash 'Install npm version' do # No idea why the nodejs cookbook doesn't do this...
      code "npm install -g npm@8.2.0"
      not_if %q{test -n "`npm -v | grep 8.2.0`"}
    end

    bash 'Install npm modules' do
      cwd current_release_directory
      user running_deploy_user
      environment(
        "NPM_CONFIG_CACHE" => "../../shared/npm/cache",
        "NPM_CONFIG_TMP" => "../../shared/npm/tmp",
        "NODE_ENV" => "production",
      )
      code "npm install"
      only_if do
        File.exists?(File.join(current_release_directory, 'package.json'))
      end
    end

    bash 'Compile the assets' do
      cwd current_release_directory
      user running_deploy_user
      environment 'RAILS_ENV' => node['cyclescape']['environment']
      code <<-EOH
        bundle exec rake assets:precompile
      EOH
    end
  end

  before_restart do
    bash 'Update seed data' do
      cwd release_path
      user new_resource.user
      environment 'RAILS_ENV' => node['cyclescape']['environment']
      code "bundle exec rake db:seed"
    end

    # Create the server ENV
    bash 'Update env configuration' do
      cwd release_path
      code <<-EOH
        echo "RAILS_ENV=#{node['cyclescape']['environment']}" > .env
      EOH
    end

    bash 'Update foreman configuration' do
      cwd release_path
      code <<-EOH
        bundle exec foreman export systemd /etc/systemd/system -a cyclescape -u cyclescape -e .env
        for service_filename in /etc/systemd/system/cyclescape-*/*.service; do
          echo "TasksMax=infinity" >> "$service_filename"
        done
        systemctl daemon-reload
      EOH
    end

    service "cyclescape.target" do
      provider Chef::Provider::Service::Systemd
      supports restart: true
      action [:restart, :enable]
    end

    bash 'Set crontab' do
      cwd release_path
      user new_resource.user
      code <<-EOH
        bundle exec whenever -i cyclescape_app --update-crontab
      EOH
      only_if { node['cyclescape']['environment'] == 'production' }
    end

    bash 'reload cron' do # old cron seemed to persist
      code "/etc/init.d/cron reload"
    end
  end

  migrate true
  migration_command <<~EOH
    echo #{node['cyclescape']['environment']};
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin RAILS_ENV=#{node['cyclescape']['environment']} bundle exec rake db:migrate
  EOH
  environment 'RAILS_ENV' => node['cyclescape']['environment']
  action :deploy
  restart_command 'touch tmp/restart.txt'
  # restart_command 'passenger-config restart-app /'
end

# deploy_revision only bundles when there is a new revision, so after a Ruby
# upgrade the current release has no gems for the new Ruby version
bash 'Bundling the gems for the current Ruby' do
  cwd "#{deploy_dir}/current"
  user 'cyclescape'
  environment bundle_env
  code bundle_install
  not_if 'bundle check', cwd: "#{deploy_dir}/current", user: 'cyclescape', environment: bundle_env
  notifies :run, 'execute[restart app on the current Ruby]'
end

# Without a deploy nothing else restarts the app or its services onto a new Ruby
execute 'restart app on the current Ruby' do
  command "touch #{deploy_dir}/current/tmp/restart.txt && systemctl restart cyclescape.target"
  action :nothing
  subscribes :run, 'link[/usr/local/ruby/current]'
  only_if { ::File.directory?("#{deploy_dir}/current/tmp") } # not yet deployed
end

bash 'create htpasswd file' do
  only_if { node["cyclescape"]["environment"] == "staging" }
  code <<-EOH
    htpasswd -bc /etc/apache2/passwords #{node["cyclescape"]["basic_auth"]["username"]} #{node["cyclescape"]["basic_auth"]["password"]}
  EOH
end

# sort out the virtual hosts, with delayed reloading of apache2
link '/etc/apache2/sites-enabled/000-default' do
  action :delete
  only_if 'test -L /etc/apache2/sites-enabled/000-default'
  notifies :reload, 'service[apache2]'
end

template '/etc/apache2/sites-available/cyclescape.conf' do
  source 'passenger.vhost.conf'
  # Apache reads its config as root; www-data must not be able to change it (piped logs run as root)
  # and on staging it holds the basic auth password
  owner 'root'
  group 'root'
  mode '0640'
  variables(
    environment: node['cyclescape']['environment'],
    server_name: node['cyclescape']['server_name'],
    basic_auth_username: node['cyclescape']['basic_auth']['username'],
    basic_auth_password: node['cyclescape']['basic_auth']['password']
  )
  notifies :reload, 'service[apache2]'
end

link '/etc/apache2/sites-enabled/cyclescape.conf' do
  to '/etc/apache2/sites-available/cyclescape.conf'
  notifies :reload, 'service[apache2]'
end

service 'systemd-timesyncd' do
  action [:enable, :start]
end

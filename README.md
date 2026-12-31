This is a collection of chef recipies that set up the server for Cyclescape.
You might need to customise them for your own situation, and pull requests
are very welcome.

# Setup

This is designed to use chef-solo from ChefDK 3.13.1 (Chef 14). First we need to
grab this repository, then install ChefDK, which includes chef-solo and berks,
then chef can take care of the rest.
The base system is ubuntu-server 24.04 LTS (22.04 and 26.04 LTS also work) so
there's not much installed already.

    cd ~
    sudo apt-get -y install git
    git clone https://github.com/cyclestreets/cyclescape-chef.git
    sudo mv cyclescape-chef /opt
    cd /opt/cyclescape-chef/

(From this point on, we could just make a magic script to do the rest.)

Now, we need to install ChefDK, or Cinc (open source drop-in replacement) can
be used.

*For ChefDK:*

Chef's download site asks for payment (HTTP 402) for the package, so copy
`chefdk_3.13.1-1_amd64.deb` from an existing server or a machine that still
has it (`sudo dpkg-repack chefdk` rebuilds the .deb from an installed copy),
then:

    sudo dpkg -i chefdk_3.13.1-1_amd64.deb

The package is amd64 only, so it won't install on ARM machines (aarch64).

*For Cinc:*

Install Cinc and Berks using:

    curl -L https://omnitruck.cinc.sh/install.sh | sudo bash -s -- -P cinc-workstation -v 26
    curl -L https://omnitruck.cinc.sh/install.sh | sudo bash -s -- -v 16

Servers don't need `bundle install`: the Gemfile is only for development.

## Development machine

To test on a development machine it is possible to use vagrant with VirtualBox.
See the debian guide to [installing VirtualBox](https://wiki.debian.org/VirtualBox)
You may need to disable secure boot in your BIOS.

```sh
sudo apt install vagrant virtualbox
vagrant plugin install vagrant-berkshelf
bundle install
bundle exec berks vendor cookbooks
vagrant up --provision
```

This works with the Ruby in Ubuntu 24.04 and 26.04. To build the gems you also
need:

```sh
sudo apt install build-essential ruby-dev ruby-bundler git libxml2-dev libxslt-dev libssl-dev autoconf
```

To update the gems:

```sh
bundle config set --local frozen false
bundle lock --update
sed -i '/^BUNDLED WITH/,$d' Gemfile.lock
bundle config set --local frozen true
bundle install
```

`BUNDLED WITH` must stay out of `Gemfile.lock`, or ChefDK's chef-solo won't start
("Could not find 'bundler'"). `.bundle/config` freezes the lock so that
`bundle install` doesn't add it back.

Note on debian https://wiki.debian.org/VirtualBox#Installation_of_non-free_edition

# Databags

If you are running this recipe with chef-solo, you need to
create the secrets databag in /etc. Unfortunately chef loads databags
before running any recipies, so it needs to be done by hand.

    sudo mkdir -p /etc/chef/databags/
    sudo mkdir -p /var/log/chef/

Then copy the example file over:

    sudo cp -r data-bags/* /etc/chef/databags/
    sudo chmod 0600 /etc/chef/databags/secrets/*

Then fill in the real values, to add the details of a mailbox you have set up on a
third-party server (Cyclescape will retrieve mail periodically from this).

    sudo nano /etc/chef/databags/secrets/*

Then run chef as normal (described below). If you are running against a chef-server,
then create the databag from the .json example using knife.

N.B. When you set up the mailbox values, and run chef (below), it'll
start processing emails from that mailbox with no further configuration
change. It's worth being cautious when setting up failover servers,
for example. In that scenario, while setting up, don't put the credentials in.
Chef will work, but there will be a slightly annoyed daemon who can't fetch any
mail. When you want to run the site live, edit the credentials and re-run chef
and it should all kick into life.

# SSL certificates

Apache is configured to require SSL certificates. Obviously the actual production signing key
can't be included in these chef scripts, otherwise anyone can set up a fake https server.

To setup SSL, overwrite the /etc/apache2/ssl/cyclescape-org.ssl.crt and cyclescape-org.ssl.nopassword.key
with the actual copies (held elsewhere).

# Running chef

At this point, chef can take care of everything else.

    cd /opt/cyclescape-chef/
    sudo berks install
    sudo berks vendor cookbooks/
    sudo chef-solo -c solo.rb -j node.json

If chef reports `No such cookbook: cyclescape`, the `cookbooks/` directory is
missing: check that `berks vendor` succeeded.

If the chef run reports that it has failed, check the log file at /var/log/chef/solo.log .

If running a test in a VM, ensure you have allocated enough memory. The installation is known to fail with, for instance, only 512M allocated.

It's easy to run chef again - for example, in order to deploy the latest version.

# New machine

This could be simplified by adding your SSH key to the cyclescape user.

```
ssh -o ForwardAgent=yes -A USER@staging.cyclescape.org
NEW_MACHINE="foo"
sudo cp -r /etc/chef/databags .
sudo chown -R $USER:$USER databags
scp -r databags $NEW_MACHINE.cyclescape.org:.
sudo cp /etc/apache2/ssl/{cert.pem,chain.pem,privkey.pem} .
sudo chown $USER:$USER cert.pem chain.pem privkey.pem
scp cert.pem chain.pem privkey.pem $NEW_MACHINE.cyclescape.org:.
rm -r cert.pem chain.pem privkey.pem databags
ssh $NEW_MACHINE.cyclescape.org
sudo mv databags /etc/chef/.
sudo chown -R root:root /etc/chef/databags
sudo mv cert.pem chain.pem privkey.pem /etc/apache2/ssl/.
sudo chown root:root /etc/apache2/ssl/{cert.pem,chain.pem,privkey.pem}

scp staging.cyclescape.org:/websites/cyclescape/backup/cyclescapeDB.sql.gz .
scp staging.cyclescape.org:/websites/cyclescape/backup/cyclescapeShared.tar.bz2 . # or cyclescapeSharedRecent.tar.bz2 for the last 2 days
sudo mv cyclescapeDB.sql.gz cyclescapeShared.tar.bz2 /websites/cyclescape/backup/
sudo chown cyclescape:cyclescape /websites/cyclescape/backup/{cyclescapeDB.sql.gz,cyclescapeShared.tar.bz2}
cd /var/www/cyclescape/current
sudo su cyclescape
touch /var/www/cyclescape/current/public/maintenance.enable # put the new server in maintenance mode
RAILS_ENV=production bundle exec rails db:drop db:create
gunzip -c /websites/cyclescape/backup/cyclescapeDB.sql.gz | psql cyclescape_production
tar -xf /websites/cyclescape/backup/cyclescapeShared.tar.bz2 -C /var/www/cyclescape/shared/
rm /var/www/cyclescape/current/public/maintenance.enable # remove maintenance mode


# on old production
cd /home/cyclescape
sudo su cyclescape
touch /var/www/cyclescape/current/public/maintenance.enable
rm -rf cyclescape_production; date; pg_dump -Fd -v -O -d cyclescape_production -j 12 -f cyclescape_production; date
cd /var/www/cyclescape/shared/system
find . -type f -mtime -1 -print0 | tar -cjpf /websites/cyclescape/backup/cyclescapeSharedRecent.tar.bz2 --null -T -
exit
sudo chown -R $USER:$USER cyclescape_production/
sudo mv /home/cyclescape/cyclescape_production/ ~/.
# on new prod
scp -r www.cyclescape.org:cyclescape_production/ .
sudo mv cyclescape_production/ /home/cyclescape/
sudo chown cyclescape:cyclescape -R /home/cyclescape/cyclescape_production
sudo su cyclescape
cd ~
pg_restore -O -d cyclescape_production -j 12 --clean --if-exists --no-owner cyclescape_production
rm /var/www/cyclescape/current/public/maintenance.enable # remove maintenance mode
```

# Upgrading Ubuntu

Rather than `do-release-upgrade` in place, build a new machine on the new
release and move the data across as above. Each release brings a new Postgres
major version (24.04 has 16, 26.04 has 18), and `pg_dump`/`pg_restore` handles
that where an in-place upgrade needs `pg_upgradecluster` with PostGIS installed
for both versions. On 26.04 ImageMagick is version 7; chef installs the same
restrictive policy in `/etc/ImageMagick-7`.

# Updating the cookbooks

If the cookbooks themselves change - for example, if you add another package,
or change the contents of one of the templates, you'll need to update and rebundle
the cookbooks, then run chef-solo:

```
sudo touch /usr/local/sbin/update-everything.sh
sudo chown root:root /usr/local/sbin/update-everything.sh
sudo chmod 700 /usr/local/sbin/update-everything.sh

# then make the file
sudo cat /usr/local/sbin/update-everything.sh
#!/usr/bin/env bash

# Safety Options
set -o errexit    # Exit immediately if a command exits with a non-zero status.
set -o nounset    # Treat unset variables as an error.
set -o pipefail   # Exit if any command in a pipeline fails.
set -o errtrace   # Ensure ERR traps are inherited.

pushd /opt/cyclescape-chef/
git pull
berks install
berks vendor cookbooks/
chef-solo -c solo.rb -j node.json
popd
```

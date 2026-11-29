#!/bin/bash

# Raspberry Pi:
#   Raspberry Pi OS 64-bit Lite (no desktop), using Raspberry Pi Imager (enable SSH and set password in settings)
#   Once imaged, cd to the boot drive and run `sed -i '' "s/rootwait/rootwait ip=<ip>/" cmdline.txt` to set a static ip
#   Before running this script, run `sudo rpi-update`, then `sudo reboot`
#
# Jetson Nano:
#   Before installing Armbian, the NVIDIA-provided image may need to be installed first (https://www.nvidia.com/jetsonnano-start/)
#   Armbian Minimal for Jetson Nano, using Etcher (SSH enabled by default as root:1234)
#   Archive image using kernel 6.1 appears to work: https://archive.armbian.com (jetson-nano/archive/Armbian_23.8.1_Jetson-nano_bookworm_current_6.1.50_minimal.img.xz)
#   Before running this script, run `echo "[[ -f ~/.bashrc ]] && . ~/.bashrc" >> ~/.bash_profile && apt install -y avahi-daemon libnss-mdns && sed -i 's/publish-workstation=no/publish-workstation=yes/' /etc/avahi/avahi-daemon.conf`, then `sudo reboot`
#
# Before running this script, if required `sudo hostnamectl hostname <hostname>`, run `sudo apt-get -y update && sudo apt-get -y upgrade && sudo apt-get -y autoremove`, then `sudo reboot`
# To run this script: `sudo apt-get -y install git && sudo git clone https://github.com/MattIPv4/home-automation /opt/home-automation && sudo chown -R $(whoami) /opt/home-automation && /opt/home-automation/bootstrap.sh`

set -e -o pipefail

# Install firewall
sudo apt-get -y install ufw

# Configure firewall
echo "y" | sudo ufw reset
sudo ufw allow 22
sudo ufw default deny
echo "y" | sudo ufw enable
sudo ufw status verbose

# Install Docker
curl -fsSL https://get.docker.com | sudo sh

# Enable and expose home automation postgres
sudo systemctl enable /opt/home-automation/postgres/postgres.service
sudo systemctl start postgres.service
sudo systemctl status postgres.service
sudo ufw allow 5432

# Enable and expose home automation backup
cp /opt/home-automation/backup/conf/s3.env.example /opt/home-automation/backup/conf/s3.env
nano /opt/home-automation/backup/conf/s3.env || true
cp /opt/home-automation/backup/conf/gdrive/accounts.conf.example /opt/home-automation/backup/conf/gdrive/accounts.conf
nano /opt/home-automation/backup/conf/gdrive/accounts.conf || true
mkdir -p /opt/home-automation/backup/conf/rclone
chmod 700 /opt/home-automation/backup/conf/rclone
for remote in $(sed -n 's/^\([a-zA-Z0-9_-]*\)|.*/\1/p' /opt/home-automation/backup/conf/gdrive/accounts.conf); do
    cp /opt/home-automation/backup/conf/gdrive/account.filter.example "/opt/home-automation/backup/conf/gdrive/$remote.filter"
    nano "/opt/home-automation/backup/conf/gdrive/$remote.filter" || true
    sudo docker compose -f /opt/home-automation/backup/docker-compose.yml run --rm --build --no-deps backup \
        rclone config create "$remote" drive scope=drive.readonly --all
done
sudo systemctl link /opt/home-automation/backup/backup.service
sudo systemctl enable /opt/home-automation/backup/backup.timer
sudo systemctl start backup.timer
sudo systemctl status backup.timer

# Enable and expose home automation grafana
cp /opt/home-automation/grafana/conf/datasources/config.yml.example /opt/home-automation/grafana/conf/datasources/config.yml
nano /opt/home-automation/grafana/conf/datasources/config.yml || true
sudo systemctl enable /opt/home-automation/grafana/grafana.service
sudo systemctl start grafana.service
sudo systemctl status grafana.service
sudo ufw allow 8080

# Enable and expose home automation speedtest
sudo systemctl enable /opt/home-automation/speedtest/speedtest.service
sudo systemctl start speedtest.service
sudo systemctl status speedtest.service
sudo ufw allow 8081

# Enable and expose home automation smokeping
cp /opt/home-automation/smokeping/conf/General.example /opt/home-automation/smokeping/conf/General
nano /opt/home-automation/smokeping/conf/General || true
sudo systemctl enable /opt/home-automation/smokeping/smokeping.service
sudo systemctl start smokeping.service
sudo systemctl status smokeping.service
sudo ufw allow 8082

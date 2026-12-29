#!/bin/sh
mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e"
CREATE USER IF NOT EXISTS 'shopuser'@'%' IDENTIFIED BY '$DB_PASSWORD';
GRANT ALL PRIVILEGES ON shoplite.* TO 'shopuser'@'%';
FLUSH PRIVILEGES;"
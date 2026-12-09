# borgbackupper
Script to make incremental file, MariaDB, Postgres and LDAP (slapd) backups
of your data to remote on Hetzner "Storage Box". Requires borg 1.x on both ends and ssh key
login without password to remote end. The Borg repository must be configured
beforehand.
The script must be executed as root.

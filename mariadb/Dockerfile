# MariaDB service. Version/flags mirror what the official Frappe compose
# stack expects: utf8mb4 everywhere and no client charset renegotiation.
FROM mariadb:10.6

CMD ["mysqld", \
     "--character-set-server=utf8mb4", \
     "--collation-server=utf8mb4_unicode_ci", \
     "--skip-character-set-client-handshake", \
     "--skip-name-resolve"]

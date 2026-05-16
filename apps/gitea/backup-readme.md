Usage:
bashchmod +x gitea-backup.sh

# Run (reads POSTGRES_PASSWORD from environment or .env)
export POSTGRES_PASSWORD=your_password
./gitea-backup.sh

# Custom backup directory
./gitea-backup.sh /mnt/backups/gitea

# Keep last 14 backups instead of 7
KEEP_LAST=14 ./gitea-backup.sh
To schedule it with cron (e.g. daily at 2am):
bashcrontab -e
# Add:
0 2 * * * POSTGRES_PASSWORD=your_password /path/to/gitea-backup.sh >> /var/log/gitea-backup.log 2>&1
One thing to confirm: run docker compose ps to verify the exact name of your db container — by default Docker Compose names it <project_folder>-db-1, which the script auto-detects, but the DB_CONTAINER fallback at the top can be adjusted if needed.
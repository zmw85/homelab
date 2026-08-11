Usage:
chmod +x gitea-backup.sh

# Run (reads POSTGRES_PASSWORD from environment or .env)
export POSTGRES_PASSWORD=your_password
./gitea-backup.sh

# Custom backup directory
./gitea-backup.sh /mnt/backups/gitea

# Keep last 14 backups instead of 7
KEEP_LAST=14 ./gitea-backup.sh
To schedule it with cron (e.g. daily at 2am):
crontab -e
# Add CRON job to root user:
0 5 * * * POSTGRES_PASSWORD=g1ttea123 /home/zmw85/apps/gitea/gitea-backup.sh >> /home/zmw85/apps/gitea/backups/gitea-backup.log 2>&1
One thing to confirm: run docker compose ps to verify the exact name of your db container — by default Docker Compose names it <project_folder>-db-1, which the script auto-detects, but the DB_CONTAINER fallback at the top can be adjusted if needed.
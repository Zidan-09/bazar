#!/bin/bash
# Deploy: Backup automatico do Bazar (backend)

set -euo pipefail

# Configurações
BACKUP_DIR="/opt/bazar/backup"
RETENTION_DAYS=14
TIMESTAMP=$(date +%F_%H%M%S)
LOG_FILE="/var/log/backup/bazar-backup.log"

mkdir -p "$BACKUP_DIR" "$LOG_FILE.DIR"
NOW=$(date +%c)

# Log: início
echo "[$NOW] Iniciando backup..." | tee -a "$LOG_FILE"

# Backup banco de dados PostgreSQL
echo "[$NOW] Backup do Banco de Dados PostgreSQL..." | tee -a "$LOG_FILE"
pg_dump -U bazar_owner -h localhost bazar > "$BACKUP_DIR/dump_$TIMESTAMP.sql"

if [ $? -eq 0 ]; then
    echo "[$NOW] Backup SQL bem sucedido." | tee -a "$LOG_FILE"
else
    echo "[$NOW] ERRO ao realizar backup SQL (existe?)" | tee -a "$LOG_FILE"
    exit 1
fi

# Backup de uploads
echo "[$NOW] Backup dos arquivos de upload..." | tee -a "$LOG_FILE"
tar -czf "$BACKUP_DIR/uploads_$TIMESTAMP.tar.gz" /opt/bazar/uploads/

if [ $? -eq 0 ]; then
    echo "[$NOW] Backup de uploads bem sucedido." | tee -a "$LOG_FILE"
else
    echo "[$NOW] ERRO ao realizar backup de uploads." | tee -a "$LOG_FILE"
    exit 1
fi

# Limpeza (retenção)
echo "[$NOW] Removendo backups antigos (> ${RETENTION_DAYS} dias)..." | tee -a "$LOG_FILE"
find "$BACKUP_DIR" -type f -mtime +${RETENTION_DAYS} -exec rm {} \;

# Tamanho atual do backup
BACKUP_SIZE=$(du -sh "$BACKUP_DIR" | cut -f1)
echo "[$NOW] Tamanho atual do diretorio backup: ${BACKUP_SIZE}" | tee -a "$LOG_FILE"

# Finalização
echo "[$NOW] Backup finalizado com sucesso." | tee -a "$LOG_FILE"

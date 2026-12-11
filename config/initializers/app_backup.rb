# Il server dell'app fa un backup completo (database e file di Active Storage) in db_backup/ (AppBackup,
# app/services/app_backup.rb): all'avvio se l'ultimo ha più di un giorno, poi lo ricontrolla ogni ora. Solo per il
# server: non per console, runner, comandi o test. Si spegne con BACKUP=0; la cartella si cambia con BACKUP_PATH.
Rails.application.config.after_initialize do
  AppBackup.start if AppBackup.enabled?
end

# Numio — deploy su Raspberry Pi

Procedura completa per portare l'applicazione dalla macchina di sviluppo al Raspberry Pi,
esposta su internet tramite Cloudflare Tunnel e protetta da Cloudflare Access.

**Architettura:**

```
utente → Cloudflare (TLS + Access: whitelist email)
           ↓ tunnel in uscita, nessuna porta aperta sul router
       cloudflared (servizio sull'host)
           ↓ http://127.0.0.1:3000
       docker compose ─┬─ app (Rails + Puma)
                       └─ db  (Postgres 16)
           ↓
       SSD esterno USB: dati Postgres, file caricati (storage) e backup
```

---

## 1. Preparazione della microSD

Da questa macchina, con **Raspberry Pi Imager**:

- Sistema operativo: **Raspberry Pi OS Lite (64-bit)** — senza desktop.
- Nelle opzioni avanzate (icona ingranaggio) imposta:
  - hostname: `numio`
  - utente e password
  - **SSH abilitato** con autenticazione a chiave pubblica
  - locale/timezone: `Europe/Rome`

Al primo avvio il Pi è già raggiungibile via rete: non servono monitor né tastiera.

```bash
ssh <utente>@numio.local
```

## 2. Sistema di base

```bash
sudo apt update && sudo apt full-upgrade -y
sudo timedatectl set-timezone Europe/Rome
sudo apt install -y git rclone
```

## 3. Montaggio dell'SSD

Collega l'SSD a una porta **USB 3.0** (quelle blu) e individua il disco:

```bash
lsblk -f
```

Formattalo (⚠️ cancella il contenuto del disco indicato) e montalo in modo permanente:

```bash
sudo mkfs.ext4 -L numio /dev/sdX1          # sostituisci sdX1 con il device reale
sudo mkdir -p /mnt/ssd
echo "LABEL=numio /mnt/ssd ext4 defaults,noatime,nofail 0 2" | sudo tee -a /etc/fstab
sudo mount -a
```

Prepara le cartelle dei dati. Il container dell'app gira come utente non privilegiato `rails`
(uid 1000), quindi le cartelle dei file e dei backup devono appartenergli:

```bash
sudo mkdir -p /mnt/ssd/numio/pgdata /mnt/ssd/numio/storage /mnt/ssd/numio/db_backup
sudo chown -R 1000:1000 /mnt/ssd/numio/storage /mnt/ssd/numio/db_backup
```

## 4. Docker

```bash
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker $USER
```

Esci e rientra via SSH perché il nuovo gruppo abbia effetto.

## 5. Codice e configurazione

```bash
git clone <url-del-repository> ~/numio
cd ~/numio
cp .env.production.example .env.production
chmod 600 .env.production
nano .env.production     # compila APP_HOST, DATA_DIR, credenziali DB, RAILS_MASTER_KEY
```

`RAILS_MASTER_KEY` è il contenuto di `config/master.key` sulla macchina di sviluppo: quel file
non è versionato, quindi va copiato a mano.

## 6. Avvio

Le immagini si costruiscono direttamente sul Pi, che è arm64:

```bash
docker compose -f docker-compose.production.yml --env-file .env.production up -d --build
docker compose -f docker-compose.production.yml --env-file .env.production logs -f app
```

La prima compilazione richiede diversi minuti. L'entrypoint esegue `db:prepare`, quindi crea
il database e applica le migrazioni al primo avvio.

Verifica:

```bash
curl -I http://127.0.0.1:3000/up
```

## 7. Migrazione dei dati esistenti

Sulla macchina di sviluppo:

```bash
pg_dump -F c batgestionale_development > numio_dump.pgc
scp numio_dump.pgc <utente>@numio.local:~/
```

Sul Pi:

```bash
docker compose -f docker-compose.production.yml --env-file .env.production cp \
  ~/numio_dump.pgc db:/tmp/dump.pgc
docker compose -f docker-compose.production.yml --env-file .env.production exec db \
  pg_restore --clean --no-owner --no-acl -U <DATABASE_USER> -d <DATABASE> /tmp/dump.pgc
```

## 8. Job schedulati

Il backup non ha bisogno di cron: lo fa il server dell'app da solo (vedi la sezione 9).

Nel container non gira cron, quindi `config/schedule.rb` (whenever) non viene usato in produzione:
il recupero dei valori dei metalli è lanciato dal cron dell'host. `crontab -e`:

```cron
0 8 * * * cd /home/<utente>/numio && docker compose -f docker-compose.production.yml --env-file .env.production exec -T app bin/rails runner 'MetalsValueGetterJob.perform_now' >> /var/log/numio-cron.log 2>&1
```

## 9. Backup e ripristino

**Backup automatico.** Il server dell'app fa da solo un backup completo **all'avvio**, se l'ultimo
ha più di 24 ore, e poi ricontrolla ogni ora: riavviare spesso il container non moltiplica i backup.
Il codice è in `AppBackup` e `AppRestore` (`app/services/`). Ogni backup è una cartella in
`/mnt/ssd/numio/db_backup`:

```
numio_production_2026-12-11_020000/
  database.dump    il database (pg_dump in formato «custom», compresso)
  storage/         i file di Active Storage (oggi l'app non ne usa, la cartella è vuota)
  manifest.json    data, database, numero di record e di file, file mancanti
```

- Si tengono gli ultimi 14 backup; i più vecchi si cancellano da soli. I file di `storage/` uguali al
  backup precedente sono collegamenti fisici allo stesso file, quindi non occupano spazio in più.
- Il backup si salva solo se `pg_dump` è riuscito, `pg_restore` sa rileggere il dump e i file sono
  stati copiati; prima è una cartella `.partial`. L'esito finisce nel log dell'app (`[backup]`):

  ```bash
  docker compose -f docker-compose.production.yml --env-file .env.production logs app | grep '\[backup\]'
  ```

- Non contiene `RAILS_MASTER_KEY`: conservala a parte (per esempio in un gestore di password).
- Si spegne con `BACKUP=0` nell'ambiente del container.

A mano (con il server acceso):

```bash
docker compose -f docker-compose.production.yml --env-file .env.production exec app bin/rails backup:create
docker compose -f docker-compose.production.yml --env-file .env.production exec app bin/rails backup:list
```

**Ripristino completo (database + file).** Va fatto a server fermo, con il database acceso:

```bash
cd ~/numio
docker compose -f docker-compose.production.yml --env-file .env.production stop app
docker compose -f docker-compose.production.yml --env-file .env.production run --rm app bin/rails backup:list
docker compose -f docker-compose.production.yml --env-file .env.production run --rm app bin/rails backup:restore
#   oppure un backup preciso: ... run --rm -e BACKUP=numio_production_2026-12-11_020000 app bin/rails backup:restore
docker compose -f docker-compose.production.yml --env-file .env.production up -d app
```

`backup:restore` mostra data e commit del backup e chiede di scrivere «ripristina» (oppure
`-e CONFERMA=ripristina`). Poi:

1. controlla il backup: manifest, dump leggibile e cartella dei file;
2. se il database c'è, **salva prima lo stato attuale** in un backup `…_prima-del-ripristino`, che la
   rotazione non cancella mai: se il ripristino era sbagliato, si torna indietro con `BACKUP=<quello>`;
3. se il database non c'è (disastro, macchina nuova) lo crea; poi lo riempie con `pg_restore --clean`
   in una sola transazione: o riesce tutto, o non cambia niente;
4. rende `storage/` identica a quella del backup (i file arrivati dopo si tolgono);
5. controlla che ogni record di Active Storage abbia il suo file.

Al riavvio l'entrypoint esegue `db:prepare`, che applica le migrazioni se il codice è più nuovo del
backup.

**Su una macchina nuova:** sezioni 1-6 con lo stesso `RAILS_MASTER_KEY`, copia la cartella del backup
in `/mnt/ssd/numio/db_backup` (proprietario 1000:1000), poi il ripristino qui sopra.

**In sviluppo** gli stessi comandi senza Docker: `bin/rails backup:create`, `bin/rails backup:list`,
`bin/rails backup:restore` (i backup sono in `db_backup/`).

### Copia fuori dalla macchina

I backup restano sullo stesso SSD dell'app: se il Pi o il disco si guastano, spariscono anche loro.
Configura una destinazione remota con `rclone config` (Google Drive, Dropbox, un altro server) e
aggiungi al crontab:

```cron
30 * * * * rclone copy /mnt/ssd/numio/db_backup <remote>:numio-backup --exclude '*.partial/**' >> /var/log/numio-cron.log 2>&1
```

`rclone copy` non cancella sul remoto i backup tolti dalla rotazione locale: ogni tanto vanno
sfoltiti a mano.

## 10. Cloudflare Tunnel e Access

Sul pannello Cloudflare, con il dominio `numio.eu` già aggiunto come zona:

1. **Zero Trust → Networks → Tunnels**: crea un tunnel, installa `cloudflared` sul Pi con il
   comando che Cloudflare fornisce (si registra come servizio di sistema e riparte da solo).
2. Configura la rotta pubblica: hostname `numio.eu` → servizio `http://127.0.0.1:3000`.
3. **Zero Trust → Access → Applications**: crea un'applicazione self-hosted sul dominio e una
   policy di tipo *Allow* che elenca le email autorizzate. Imposta la durata della sessione
   (per esempio 30 giorni) per non richiedere il codice a ogni accesso.

Da questo momento l'app è raggiungibile in HTTPS da qualsiasi rete, solo per chi è in whitelist.

## 11. Aggiornamenti futuri

```bash
cd ~/numio
git pull
docker compose -f docker-compose.production.yml --env-file .env.production up -d --build
```

Gli utenti non devono fare nulla: al successivo accesso trovano la versione aggiornata.

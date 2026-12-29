# Produces the three artifacts needed to migrate inventory.local to Railway.
# Run this from your BENCH ROOT (the folder containing the apps/ and sites/
# directories), with `bench` on PATH. It does not touch the site otherwise.

param(
    [string]$SiteName = "inventory.local"
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path (Join-Path "sites" $SiteName))) {
    throw "No site folder 'sites/$SiteName' under the current directory. Run this from the bench root."
}

Write-Host "== taking backup (db + public + private files) =="
bench --site $SiteName backup --with-files
if ($LASTEXITCODE -ne 0) { throw "bench backup failed" }

$backupDir = Join-Path "sites" $SiteName | Join-Path -ChildPath "private" | Join-Path -ChildPath "backups"
$latest = Get-ChildItem $backupDir |
    Where-Object { $_.LastWriteTime -gt (Get-Date).AddMinutes(-10) } |
    Sort-Object LastWriteTime

if (-not $latest) { throw "No fresh backup files found in $backupDir" }

Write-Host "`n== fresh backup artifacts (upload these three; keep the URLs private/expiring) =="
$latest | ForEach-Object {
    Write-Host ("  {0}  ({1:N1} MB)" -f $_.FullName, ($_.Length / 1MB))
}

$db     = $latest | Where-Object Name -like "*database.sql.gz" | Select-Object -First 1
$pub    = $latest | Where-Object Name -like "*-files.tar" -and -notlike "*private-files.tar" | Select-Object -First 1
$priv   = $latest | Where-Object Name -like "*private-files.tar" | Select-Object -First 1

Write-Host "`n== Railway app-service variables to set =="
Write-Host ("  BACKUP_DB_URL            <- signed URL of {0}" -f $db.Name)
if ($pub)  { Write-Host ("  BACKUP_PUBLIC_FILES_URL  <- signed URL of {0}"  -f $pub.Name) }
if ($priv) { Write-Host ("  BACKUP_PRIVATE_FILES_URL <- signed URL of {0}" -f $priv.Name) }

$enc = (Get-Content (Join-Path "sites" $SiteName "site_config.json") | ConvertFrom-Json).encryption_key
Write-Host "  ENCRYPTION_KEY           <- site_config.json encryption_key (value withheld here; copy it yourself)"

Write-Host "`nDone. Host the three files at private/expiring URLs (S3 presigned, Azure blob SAS,"
Write-Host "a one-shot file.io link, or similar), set the variables above on the Railway app"
Write-Host "service, then redeploy. The entrypoint restores them on first boot."

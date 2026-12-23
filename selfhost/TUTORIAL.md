# TPC2Do selbst hosten (NAS / eigener Rechner, Linux)

Du brauchst: Docker mit Compose, git, mindestens 4 GB freien RAM. Die Ports 80 und 443 müssen frei sein
(viele NAS-Oberflächen belegen sie selbst, dann die Weboberfläche der NAS umstellen).

1. Das ganze Repository auf den Rechner kopieren.
2. `cd selfhost && ./setup.sh meine-nas.local` (Name oder IP, unter der der Rechner erreichbar ist)
3. Beim ersten Lauf stoppt das Skript: in `selfhost/supabase/.env` ALLE Beispiel-Passwörter und Schlüssel ersetzen
   (Anleitung: https://supabase.com/docs/guides/self-hosting/docker), dann das Skript erneut starten.
4. `https://meine-nas.local` öffnen und mit E-Mail und Passwort registrieren.

**Zertifikat:** Caddy stellt ein eigenes aus. Der Browser warnt, bis du Caddys Stammzertifikat auf dem Gerät importierst:
`docker compose -f web.yml cp tpc2do-web:/data/caddy/pki/authorities/local/root.crt .`
Die Android-App vertraut selbst importierten Zertifikaten nicht. Dafür braucht es ein echtes Zertifikat (eigene Domain) oder Tailscale.

**Nicht ins Internet stellen**, ohne die Supabase-Sicherheitshinweise gelesen zu haben. Für unterwegs lieber Tailscale/VPN.
`selfhost/supabase/` und `selfhost/www/` nie auf GitHub hochladen (steht in `selfhost/.gitignore`).

**Backup:** `docker exec supabase-db pg_dump -U postgres postgres > backup.sql` (und `.env` getrennt sicher aufbewahren).

**Admin:** Der Admin für Meldungen ist das Konto, das die `schema.sql` dafür einträgt (`Limo4317`). Für deinen Freund
in der Tabelle `app_admins` seine Konto-ID eintragen.

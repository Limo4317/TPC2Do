# Self-hosting TPC2Do (NAS / own computer, Linux)

*English first, German below.*

You need Docker with Compose, git and at least 4 GB of free RAM. Ports 80 and 443 must be free
(many NAS web interfaces use them; move the NAS interface to other ports then).

1. Copy the whole repository to the machine.
2. `cd selfhost && ./setup.sh my-nas.local` (the name or IP under which the machine is reachable)
3. The first run stops: replace ALL example passwords and keys in `selfhost/supabase/.env`
   (guide: https://supabase.com/docs/guides/self-hosting/docker), then run the script again.
4. Open `https://my-nas.local` and sign up with e-mail and password.

**Certificate:** Caddy issues its own. The browser warns until you import Caddy's root certificate on the device:
`docker compose -f web.yml cp tpc2do-web:/data/caddy/pki/authorities/local/root.crt .`
The Android app does not trust user-imported certificates; it needs a real certificate (own domain) or Tailscale.

**Do not expose it to the internet** before reading Supabase's security notes. Use Tailscale/VPN on the go.
Never upload `selfhost/supabase/` or `selfhost/www/` to GitHub (they are listed in `selfhost/.gitignore`).

**Backup:** `docker exec supabase-db pg_dump -U postgres postgres > backup.sql` (keep `.env` safe separately).

**Admin:** The admin for abuse reports is the account that `schema.sql` registers (`Limo4317`). On another
installation, add your own account ID to the `app_admins` table.

---

# Deutsch: TPC2Do selbst hosten (NAS / eigener Rechner, Linux)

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

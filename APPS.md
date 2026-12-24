# Build and install the apps

*English first, [German below](#deutsch-apps-bauen-und-installieren).*

## Web app (PWA)
After uploading to GitHub Pages, click the install icon in the address bar of Brave/Chrome/Edge
(Android: menu → "Install app"). Open it once while online; after that it also starts offline.

## Windows, Linux, Android
GitHub → Actions → "Build apps" → "Run workflow". When the run is done, download the files under "Artifacts":
TPC2Do-Setup.exe / TPC2Do-Portable.exe, TPC2Do.AppImage (`chmod +x`), TPC2Do.apk.

- The programs are not signed: Windows SmartScreen warns you ("More info" → "Run anyway").
- GitHub/Discord login opens in your normal browser and returns to the app. Add both addresses in Supabase
  under Auth → URL Configuration → Redirect URLs: `http://127.0.0.1:47821/oauth` (PC) and
  `io.github.limo4317.tpc2do://login` (Android).
- Local lists of the app are separate from those in the browser.
- **Android, important:** Without your own signing key every APK is signed differently. Updating then requires
  uninstalling first, which deletes local lists. So create a key once:
  `keytool -genkeypair -keystore debug.keystore -storepass android -keypass android -alias androiddebugkey -keyalg RSA -validity 10000 -dname CN=TPC2Do`
  then store the output of `base64 -w0 debug.keystore` as the secret `ANDROID_DEBUG_KEYSTORE_B64`. Never commit the file.

---

# Deutsch: Apps bauen und installieren

## Als Web-App (PWA)
Nach dem Upload auf GitHub Pages: in Brave/Chrome/Edge auf das Installieren-Symbol in der Adressleiste
(Android: Menü → "App installieren"). Einmal online öffnen, danach startet sie auch ohne Internet.

## Windows, Linux, Android
GitHub → Actions → "Build apps" → "Run workflow". Nach dem Lauf die Dateien unter "Artifacts" laden:
TPC2Do-Setup.exe / TPC2Do-Portable.exe, TPC2Do.AppImage (`chmod +x`), TPC2Do.apk.

- Die Programme sind nicht signiert: Windows SmartScreen warnt ("Weitere Informationen" → "Trotzdem ausführen").
- Die GitHub-/Discord-Anmeldung öffnet sich im normalen Browser und kehrt danach in die App zurück. Dafür in
  Supabase unter Auth → URL Configuration → Redirect URLs beide Adressen eintragen:
  `http://127.0.0.1:47821/oauth` (PC) und `io.github.limo4317.tpc2do://login` (Android).
- Lokale Listen der App sind getrennt von denen im Browser.
- **Android, wichtig:** Ohne eigenen Signaturschlüssel wird jede APK anders signiert. Ein Update geht dann nur nach
  Deinstallieren, und dabei sind lokale Listen weg. Deshalb einmal einen Schlüssel erzeugen:
  `keytool -genkeypair -keystore debug.keystore -storepass android -keypass android -alias androiddebugkey -keyalg RSA -validity 10000 -dname CN=TPC2Do`
  dann `base64 -w0 debug.keystore` als Secret `ANDROID_DEBUG_KEYSTORE_B64` speichern. Die Datei nie ins Repo legen.

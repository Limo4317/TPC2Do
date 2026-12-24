# Build and install the apps

*English first, [German below](#deutsch-apps-bauen-und-installieren).*

## Web app (PWA)
After uploading to GitHub Pages, click the install icon in the address bar of Brave/Chrome/Edge
(Android: menu → "Install app"). Open it once while online; after that it also starts offline.

## Windows, Linux, Android
GitHub → Actions → "Build apps" → "Run workflow". When the run is done, download the files under "Artifacts":
TPC2Do-Setup.exe / TPC2Do-Portable.exe, TPC2Do.AppImage (`chmod +x`), TPC2Do.apk.

- The programs are not signed: Windows SmartScreen warns you ("More info" → "Run anyway").
- In the apps you sign in with e-mail/account name and password. GitHub login works on the PC only if
  `http://127.0.0.1:47821/` is listed in Supabase under Auth → Redirect URLs, and not in the Android app.
  If you only use GitHub login, set a password in the web app first.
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
- In den Apps geht die Anmeldung per E-Mail/Kontoname und Passwort. GitHub-Login: auf dem PC nur, wenn
  `http://127.0.0.1:47821/` in Supabase unter Auth → Redirect URLs steht; in der Android-App nicht.
  Wer nur GitHub-Login hat, setzt sich vorher im Web ein Passwort.
- Lokale Listen der App sind getrennt von denen im Browser.
- **Android, wichtig:** Ohne eigenen Signaturschlüssel wird jede APK anders signiert. Ein Update geht dann nur nach
  Deinstallieren, und dabei sind lokale Listen weg. Deshalb einmal einen Schlüssel erzeugen:
  `keytool -genkeypair -keystore debug.keystore -storepass android -keypass android -alias androiddebugkey -keyalg RSA -validity 10000 -dname CN=TPC2Do`
  dann `base64 -w0 debug.keystore` als Secret `ANDROID_DEBUG_KEYSTORE_B64` speichern. Die Datei nie ins Repo legen.

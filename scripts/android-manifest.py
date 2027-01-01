"""Adds microphone permission and the login return link to the freshly generated AndroidManifest.xml."""
import sys

path = sys.argv[1]
xml = open(path, encoding='utf-8').read()

if 'android.permission.RECORD_AUDIO' not in xml:
    perms = ('    <uses-permission android:name="android.permission.RECORD_AUDIO" />\n'
             '    <uses-permission android:name="android.permission.MODIFY_AUDIO_SETTINGS" />\n')
    assert '</manifest>' in xml
    xml = xml.replace('</manifest>', perms + '</manifest>')

if 'android:scheme="io.github.limo4317.tpc2do"' not in xml:
    link = ('    <intent-filter>\n'
            '                <action android:name="android.intent.action.VIEW" />\n'
            '                <category android:name="android.intent.category.DEFAULT" />\n'
            '                <category android:name="android.intent.category.BROWSABLE" />\n'
            '                <data android:scheme="io.github.limo4317.tpc2do" android:host="login" />\n'
            '            </intent-filter>\n'
            '        </activity>')
    assert '</activity>' in xml
    xml = xml.replace('</activity>', link, 1)

if 'android.permission.WRITE_EXTERNAL_STORAGE' not in xml:      # Documents folder on Android 10 and older
    old = ('    <uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE" android:maxSdkVersion="29" />\n'
           '    <uses-permission android:name="android.permission.WRITE_EXTERNAL_STORAGE" android:maxSdkVersion="29" />\n')
    xml = xml.replace('</manifest>', old + '</manifest>')

if 'requestLegacyExternalStorage' not in xml:
    assert '<application' in xml
    xml = xml.replace('<application', '<application android:requestLegacyExternalStorage="true"', 1)

open(path, 'w', encoding='utf-8').write(xml)

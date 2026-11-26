# Odfin-Container-Images

Ein Debian-Trixie-Host (amd64) erstellt mit `debootstrap` ein Basisimage und
darauf aufbauende Temurin-JDK-Images. Veröffentlichte Digests werden mit
Cosign signiert. Der private Schlüssel verlässt den Host nicht; der öffentliche
Sigstore-Transparenzlog wird nicht verwendet.

**Voraussetzungen:** Root-Zugriff, laufender Docker-Daemon, Zugang zur Registry
`odfin-docker.optadata.io/devop` und zu Debian sowie Adoptium. Die Registry muss
Image-Pushes, Cosign-Signaturen und das Kopieren von Manifesten unterstützen.
Java 27 und die anderen konfigurierten Pakete müssen für Trixie/amd64 im
Adoptium-Repository verfügbar sein. Fehlende Pakete oder nicht erreichbare
Quellen sind Fehler, keine Meldung „kein Update“.

Nur auf einem dedizierten, vertrauenswürdigen Build-Host ausführen. Docker und
die Root-Builds stellen selbst eine privilegierte Umgebung dar. Die
Mount-Operationen des Basis-Builds laufen in einem privaten Mount-Namespace.

## Einmaliges Setup

1. Repository als `/opt/odfin-image-builder` bereitstellen. Optional PEM-Dateien
   mit **genau einem gültigen CA-Zertifikat pro Datei** unter
   `/usr/local/share/ca-certificates/oda*.crt` ablegen. Ohne passende Dateien
   wird ohne Odfin-Zertifikate gebaut. Vorhandene Dateien werden validiert.
2. Docker für **root** an der Registry anmelden, beispielsweise interaktiv mit
   `docker login odfin-docker.optadata.io`. Für zeitgesteuerte Läufe müssen
   diese Zugangsdaten dauerhaft gültig und für Docker, Skopeo und Cosign unter
   `/root/.docker/config.json` verfügbar sein.
3. Den vollständigen Fingerabdruck des Adoptium-APT-Signierschlüssels über
   einen **unabhängigen vertrauenswürdigen Kanal** prüfen, etwa anhand der
   [Adoptium-Dokumentation](https://adoptium.net/installation/gpg-verification/).
   Dann als root ausführen:

   ```bash
   cd /opt/odfin-image-builder
   sudo ./setup.sh
   ```

   Das Setup fragt den geprüften Fingerabdruck ab; alternativ kann er bei
   nicht-interaktiver Ausführung über `ADOPTIUM_FINGERPRINT` übergeben werden.
   Der heruntergeladene Schlüssel wird nur bei exakter Übereinstimmung
   installiert. Für einen Schlüsselwechsel den neuen Schlüssel unabhängig
   prüfen und den bestehenden Keyring bewusst ersetzen; nicht blind vertrauen.

Das Setup prüft Debian Trixie, amd64 und Docker und installiert benötigte
Pakete einschließlich Cosign und jq über authentifizierte Debian-Paketquellen.
Ist Cosign dort nicht verfügbar, schlägt das Setup ausdrücklich fehl; keine
ungeprüfte Binärdatei wird automatisch heruntergeladen. Es
erzeugt, falls noch nicht vorhanden, ein verschlüsseltes Cosign-Schlüsselpaar
und ein zufälliges Passwort. Dateien liegen in `/etc/odfin-image-builder`:

| Datei | Zweck |
|---|---|
| `cosign.key` | Privater Signierschlüssel, nur root lesbar |
| `cosign.password` | Passwort für automatische Signierung, nur root lesbar |
| `cosign.pub` | Öffentlicher Prüfschlüssel |
| `adoptium.gpg` | Verifizierter Adoptium-APT-Schlüssel |

Schlüssel, Passwort und `/var/lib/odfin-image-builder/state.json` getrennt
und sicher sichern. Ein Verlust oder Zurücksetzen des Zustands darf nicht dazu
führen, dass bestehende Versions-Tags überschrieben werden. Das Passwort und
der private Schlüssel liegen für den unbeaufsichtigten Betrieb auf demselben
Host: Wer dort Root-Zugriff erlangt, kann signieren. Der öffentliche Schlüssel
muss den verifizierenden Systemen über einen vertrauenswürdigen Weg
bereitgestellt werden.

## Initialer Build und Updates

```bash
sudo bash /opt/odfin-image-builder/build.sh init
# Danach jederzeit:
sudo bash /opt/odfin-image-builder/build.sh update
```

`init` startet bei `v1` und verweigert einen bereits vorhandenen lokalen
Zustand. Ein fehlgeschlagener oder unterbrochener Lauf wird mit `update`
fortgesetzt; `init` nicht erneut ausführen und den Zustand nicht löschen.
Ein lokales Lock verhindert parallele Läufe auf diesem Host.

Das Update prüft die installierten Paketversionen gegen authentifizierte
Paketquellen sowie die jeweils relevanten Build-Eingaben. Änderungen am
Basisimage bauen alle abhängigen Images erneut; Änderungen nur an einem
Java-Image bauen nur dieses Image und dessen Abhängige. Ein neuer Build
verwendet keinen Docker-Build-Cache. Das Basisimage enthält `trixie`,
`trixie-updates` und `trixie-security`.

Jede Veröffentlichung erhält ein unabhängiges, aufsteigendes Versions-Tag
und zusätzlich `latest`, zum Beispiel:

```text
odfin-docker.optadata.io/devop/debian-trixie-base:v1
odfin-docker.optadata.io/devop/debian-trixie-base:latest
odfin-docker.optadata.io/devop/debian-trixie-java-21:v1
odfin-docker.optadata.io/devop/debian-trixie-java-21:latest
```

`latest` wird erst nach dem Push und erfolgreicher Signaturprüfung aktualisiert.
Jedes Java-Image verwendet den **Digest** seines veröffentlichten Elternimages.
Eine bereits vorhandene `vN` mit anderem Digest wird nicht überschrieben; die
Registry **muss** Versions-Tags zusätzlich als unveränderlich schützen; die
Abfrage und das Setzen eines Tags sind nicht atomar. Diese Regel für `vN`
konfigurieren, nicht pauschal für `latest`, `build-*` oder Cosign-Signaturen.
`build-*`-Tags bleiben
für Wiederanläufe erhalten und können nach abgeschlossener Veröffentlichung
gemäß Registry-Richtlinie entfernt werden. Bis zur Speicherung des gepushten
Digests wird das lokale Docker-Image für einen Wiederanlauf benötigt: Dieses
Image nicht durch Bereinigung entfernen. Fehlt es oder hat sich seine ID
geändert, bricht der Lauf ab und benötigt manuelle Wiederherstellung.
Ändern sich Eingaben vor oder während eines unvollständigen Builds, müssen die
ursprünglichen Dateien wiederhergestellt werden, bevor er fortgesetzt wird.
Die `latest`-Tags
verschiedener Repositories werden nicht transaktional gleichzeitig aktualisiert.
Der Build-Host muss der einzige Publisher dieser Tags sein. Stimmen gespeicherter
Zustand und Registry nicht überein, bricht das Update ab statt fremde Änderungen
zu überschreiben.

Für reproduzierbare Deployments statt eines Tags den signierten Digest pinnen.
Gepinnte Versionen erhalten nicht automatisch Sicherheitsupdates. Beispiel für
die Verifikation mit dem auf sicherem Weg verteilten öffentlichen Schlüssel:

```bash
cosign verify --insecure-ignore-tlog --key cosign.pub \
  odfin-docker.optadata.io/devop/debian-trixie-java-21@sha256:...
```

Das Abschalten der Transparenzlog-Prüfung ist hier erforderlich, da keine
Einträge dorthin hochgeladen werden. Die Signatur bestätigt Identität und
Integrität, nicht Schwachstellenfreiheit.

## Zertifikate und Laufzeit

Odfin-Zertifikate werden im Basisimage in den Debian-CA-Store aufgenommen.
Beim Java-Build importiert `keytool` sie zusätzlich einzeln in den jeweiligen
JDK-Truststore, auch bei Java 8. Änderungen am Zertifikatssatz lösen einen
neuen Basis-Build und damit neue Java-Images aus. Eigene Truststores oder
`javax.net.ssl.trustStore`-Overrides in Anwendungen müssen separat gepflegt
werden.

Alle bereitgestellten Images verwenden UID/GID `10001:10001` und `/app`.
Das Deployment muss Non-Root und weitere Laufzeitschutzmaßnahmen selbst
erzwingen; der Image-`USER` ist überschreibbar. Bei schreibgeschütztem
Root-Dateisystem benötigte Verzeichnisse wie `/tmp` separat bereitstellen.

## Zeitsteuerung

Nach einem erfolgreichen initialen Build optional als root:

```bash
sudo install -m 0644 /opt/odfin-image-builder/systemd/odfin-image-update.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now odfin-image-update.timer
sudo journalctl -u odfin-image-update.service
```

Fehler führen zu einem fehlgeschlagenen Service-Lauf und werden im Journal
gemeldet; Monitoring dafür muss separat eingerichtet werden.

## Erweiterung

`images.json` definiert Images in Abhängigkeitsreihenfolge. Für ein weiteres
Image `name`, eindeutiges `repository`, `parent`, `dockerfile`, optionale
`args` und optional eine Liste weiterer benötigter `inputs` ergänzen. Das
Dockerfile muss `ARG BASE_IMAGE` vor `FROM` akzeptieren; angegebene Inputs
werden in den Build-Kontext kopiert und bei Änderungen beobachtet.
Das fertige Image muss Debian/APT für die Updateprüfung und den Benutzer
`10001:10001` mit schreibbarem `/app` behalten. Das Beispiel `Dockerfile.java`
zeigt das Schema. Die neue Komponente erhält beim nächsten Update `v1`.

Dieses Verfahren erkennt APT-Paketupdates; Software aus anderen Quellen, etwa
Python-Pakete von PyPI oder manuell heruntergeladene Dateien, benötigt eine
eigene zuverlässige Änderungserkennung und Versionierung. Änderungen nur auf
einem entfernten Server werden durch das generische Dockerfile nicht erkannt.

## Tests

Im Projektverzeichnis `bash -n *.sh tests/*.sh`, `bash tests/test_decisions.sh`,
`bash tests/test_build.sh` und `bash tests/test_java_cas.sh` ausführen. Die
ersten beiden Funktionstests simulieren Docker und die Registry; der
Truststore-Test benötigt lokal `keytool` und `openssl` und erzeugt eigene
Testzertifikate im Projektverzeichnis. Sie ersetzen keinen End-to-End-Test
auf einem dedizierten Trixie-Host mit separater Test-Registry. Vor der
Produktion insbesondere Paketverfügbarkeit aller Java-Versionen, Registry-
Manifestkopien, Cosign-Signaturen und Wiederanläufe dort testen.

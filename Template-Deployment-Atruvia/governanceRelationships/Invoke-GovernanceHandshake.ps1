#Requires -Version 7.6

<#
.SYNOPSIS
    Governance-Handshake in einem Prozess: Der Member (Governed Tenant) sendet eine Governance-Einladung an den Master
    (Governing Tenant), der Master legt je Policy Template einen Governance Request an, und der Member nimmt ihn an.

.DESCRIPTION
    Die Verwendung der AzureApiEngine steht unter dem Vorbehalt der schriftlichen Freigabe durch Lennart.

    Der Handshake zwischen Master (Governing Tenant) und Member (Governed Tenant) besteht aus drei Schritten:
      1. Der Member sendet eine Governance-Einladung an den Master.
      2. Der Master antwortet mit einem Governance Request, der ein Policy Template trägt.
      3. Der Member nimmt den Request an; danach besteht die Governance-Beziehung.

    Phase 1 (Schritt 1) sendet die Einladung und bestätigt sie im Master. Phase 2 (Schritte 2 und 3) läuft mit
    -ConfigurationPath in derselben offenen Member-Sitzung, ohne zweite Anmeldung des Members: Sie ermittelt die
    verwalteten Templates der Tenant-Gruppe des Members (Schritt 7), gleicht sie mit den aktiven Beziehungen und den
    offenen Requests des Members ab (Missing, Stale, Current, PendingRequest), legt für fehlende und veraltete Templates
    je einen Request im Master an, nimmt ihn im Member an und prüft im Master, dass die Beziehung aktiv ist (Schritt 9).
    Verwaiste (Orphan) und leere (Empty) Beziehungen meldet der Abgleich ohne Rückfrage. Erst in der Phase BEENDEN,
    nachdem Requests angelegt, angenommen und geprüft sind, liest das Skript aktive Beziehungen erneut, klassifiziert
    sie und fragt je Kandidat einzeln nach einer getippten Bestätigung (erste 8 Zeichen der Beziehungs-ID). Nur danach
    wird beendet (siehe "Beenden verwaister und leerer Beziehungen"). Ohne -ConfigurationPath entfällt Phase 2, und es
    läuft nur Phase 1.

    Das Skript ist der einzige Produktiveinstieg: ein Skript, ein Terminal, eine Engine. Anmeldung und alle
    Microsoft-Graph-Aufrufe (v1.0; einzige Ausnahme ist der einmalige Rückfall auf beta, wenn das Anlegen eines
    Requests mit v1.0 fehlschlägt) laufen über die AzureApiEngine, die einmal gestartet und im finally-Block
    gestoppt und freigegeben wird. Alle Tokens bleiben im Arbeitsspeicher. Es gibt weder ein zweites Fenster noch
    Statusdateien oder Laufordner; Tokens werden nie auf die Festplatte, in die Logdatei oder in Fehlermeldungen
    geschrieben.

    Ablauf:
      1. Parameter prüfen, Member-Liste bilden (höchstens 20 Member je Lauf), Engine-Modul prüfen und laden. Die
         Zeile #Requires -Version 7.6 stoppt jede ältere PowerShell-Version, auch Windows PowerShell 5.1.
      2. Die Tenant-IDs aller Tenants zuerst auflösen (Resolve-AzureTenantId). Mit -ConfigurationPath wird die
         Konfiguration davor gelesen: Gehört sie nicht zum Master, endet der Lauf vor jeder Auflösung und Anmeldung.
         Danach steht die Tenant-Gruppe jedes Members fest (siehe Schritt 7).
      3. Am Master anmelden (Browser). Das Konto wählt der Operator; es gibt keine Konto-Vorgaben. Vor dem ersten
         Graph-Aufruf wird geprüft: Tenant-ID, delegiertes Token, alle erforderlichen Scopes.
      4. Rolle im Master verwenden, per PIM aktivieren oder, wenn sie weniger als 15 Minuten läuft und
         -RenewExpiringRole gesetzt ist, erneuern (feste Reihenfolge, siehe unten). Nach einer Aktivierung oder
         Erneuerung meldet das Skript ein zweites Mal an, damit das Token die Rolle im Claim wids enthält.
      5. Je Member Tenant-ID und Modus bestimmen (nur lesend):
         onboarding     Zwischen Master und Member besteht keine aktive Beziehung. Der Member sendet eine
                        Einladung.
         reconciliation Es besteht mindestens eine aktive Beziehung (status active). Es wird keine Einladung
                        gesendet; Anmeldung und Rolle werden bestätigt, danach folgt Phase 2 (Schritt 9). Ohne
                        -ConfigurationPath bleibt es bei Status Ready nach der Anmeldung.
         Der Verwaltungsfilter für Phase 2 (Test-ManagedRelationship: nicht addOnTenant, nicht Template default,
         status active) beeinflusst den Modus nicht.
      6. Nur wenn mindestens ein Member im Modus onboarding ist: Einstellung canReceiveInvitations des Masters
         lesen. Ist sie aus, bricht das Skript vor der ersten Member-Anmeldung ab. Ein Fehler beim Master
         (Tenant-ID, Anmeldung, Rolle, Einladungseinstellung) beendet den Lauf mit einer Ausnahme, bevor ein Member
         bearbeitet wird. Eine nicht auflösbare Tenant-ID eines Members macht nur diesen Member zu Failed.
      7. Template-Ermittlung (Phase 2, nur lesend, nur mit -ConfigurationPath; sonst entfällt sie, und das Log nennt
         den Grund). Die Gruppe eines Members kommt aus der Konfiguration: tenantGroupBank (Template-Präfix Bnk),
         tenantGroupInhouse (Atr) und tenantGroupResource (Rss). Ein Member gehört genau einer Gruppe an; steht er in
         mehreren oder in keiner, ist er Failed, denn die Gruppe wird nie geraten. Danach liest der Master die
         Policy Templates aus Graph (GET governancePolicyTemplates, alle Seiten, nie aus dem Ordner
         governanceTemplates). Verwaltet sind Templates mit dem Namen <Präfix>-Tier<n>-<nn> (ohne Beachtung der
         Groß-/Kleinschreibung), nie das Template default. Je Member erscheint auf der Konsole eine kurze Zeile mit
         Gruppe, Präfix und Zählung und je Template eine Zeile mit Name, Version und Zahl der Zuweisungen; die Logdatei
         bekommt die Tabelle (Member, Group, Prefix, Template, Version, Tier, Assignments, Applications) und die Zählung
         (verwaltet, andere Gruppen ignoriert, nicht verwaltete Namen mit dem Präfix, default übersprungen), die Konsole
         mit -Diagnostic ebenfalls. Hat die Gruppe keine verwalteten Templates, ist der
         Member Failed (zuerst New-GovernancePolicyTemplate.ps1 ausführen). Eine Ausnahme ist ein Member im Modus
         reconciliation (er hat aktive Beziehungen): Er meldet sich trotzdem an; erst nach der Request-Prüfung wird
         gefragt, ob verwaiste oder leere Beziehungen beendet werden sollen. Ein Member mit Fehler meldet sich nie
         an. Der Schritt liest nur, auch unter -WhatIf, und gilt für beide Modi.
      8. Je Member nacheinander: Restlaufzeit des Master-Tokens prüfen (mindestens 15 Minuten), am Member anmelden,
         Rolle bereitstellen, Restlaufzeit des Member-Tokens prüfen, Einladung (eine gültige vorhandene
         wiederverwenden, sonst senden) und Bestätigung im Master über Graph (Backoff für die Propagation). Die
         Member-Sitzung bleibt bis zum Ende oder Fehlschlag dieses Members offen. Ein Fehler bei einem Member,
         auch ein geöffneter Schutzschalter der Engine, macht nur diesen Member zu Failed; der Stapel läuft weiter.
      9. Abgleich, Request und Annahme (Phase 2, nur mit -ConfigurationPath) je Member in derselben Sitzung und in
         beiden Modi (bei onboarding nach der bestätigten Einladung):
         a. Der Master liest die aktiven Beziehungen des Members (status active; das Template default zählt nie)
            und seine offenen Requests (status pending).
         b. Je verwaltetem Template (policyId gleich Template-ID, Versionen als Zahlen verglichen): Missing (keine
            aktive Beziehung), Stale (die Version des Snapshots weicht ab), Current (gleiche Version) oder
            PendingRequest (für das Template liegt schon ein offener Request vor; es wird kein weiterer angelegt und
            der offene nicht angenommen). Orphan (Beziehung ohne Template im Master) und Empty (Beziehung, deren
            Template jetzt weder Rollenzuweisungen noch Anwendungen hat) erscheinen als WARNING auf der Konsole und in
            der Logdatei; hier wird nichts gefragt und nichts beendet. Ein leeres Template wird nicht erneuert, sondern
            erst in BEENDEN angeboten;
            OtherGroup (Template einer anderen Gruppe) erscheint ohne Warnung und wird nie beendet.
         c. Unter -WhatIf endet der Ablauf hier und nennt, was gesendet würde.
         d. Der Master legt je Missing oder Stale Template einen Request an (POST governanceRequests, v1.0, mit
            governedTenantId und tenantGovernancePolicyTemplate@odata.bind; scheitert v1.0, folgt einmal beta mit
            governancePolicyTemplate@odata.bind, und der Rückfall wird protokolliert). Lehnt Microsoft Graph ab, weil
            für das Template schon eine aktive Beziehung besteht, zählt es als Current und nicht als Fehler.
         e. Der Member listet seine offenen Requests, ordnet jeden angelegten Request über die Request-ID aus der
            Antwort und über die policyId zu, zeigt den Snapshot in einem Rahmen (Template mit Version, je
            Rollenzuweisung Gruppe und Rolle, Anwendungen und der Hinweis, dass die Annahme dem Master diese Rollen im
            Member-Tenant gewährt) und nimmt ihn an
            (PATCH status accepted). Jede Annahme fragt nach (ConfirmImpact High); mit -Confirm:$false entfällt
            die Rückfrage.
         f. Der Master liest die Beziehungen (Backoff 2, 4, 8, 16, danach 30 Sekunden, Zeitlimit -TimeoutMinutes), bis
            zu jedem angenommenen Request eine aktive Beziehung mit der erwarteten policyId und Version besteht.
         g. Zuletzt folgt BEENDEN: Nur nach fehlerfreier Request-Erstellung, Annahme und Prüfung liest das Skript aktive
            Beziehungen im Master erneut und klassifiziert Orphan und Empty. Es prüft Scope und Rolle vor jeder Frage,
            fragt einzeln durch Eingabe der ersten 8 Zeichen der Beziehungs-ID und beendet jede bestätigte Beziehung
            einzeln (PATCH status terminated, v1.0); der Master prüft mit Backoff, dass sie nicht mehr aktiv ist.
         Ready ist der Member nur, wenn alles gelang; sonst Failed mit den Problemen in der Meldung.

    Beenden verwaister und leerer Beziehungen: Ein Lauf entdeckt früh und fragt zuletzt: suchen und melden, Requests
    anlegen, annehmen, prüfen und erst dann einzeln nachfragen und beenden (nur mit -ConfigurationPath, weil nur dann
    die Templates des Masters bekannt sind).
      - Angeboten werden aktive Beziehungen mit createdType approvedByAdmin, die Orphan (policyId passt zu keinem
        Template des Masters, in keiner Gruppe) oder Empty sind (das verwaltete Template hat weder Rollenzuweisungen noch
        Anwendungen). Nie angeboten werden OtherGroup, das Template default, addOnTenant und jede andere Beziehung. Das
        Skript prüft auch Gruppen ohne verwaltete Templates. Hat der Master keine Template-Liste geliefert (Lesefehler
        oder gar kein Template), wird nichts angeboten: Eine leere Liste nach einem Fehler macht nie jede Beziehung zu
        einer verwaisten.
      - Discovery meldet Orphan und Empty ohne Frage. In der Phase BEENDEN, nach Anmeldung am Member und nach fehlerfreier
        Request-Erstellung, Annahme und Prüfung, liest das Skript aktive Beziehungen des Members frisch im Master und
        klassifiziert sie erneut. Eine in diesem Lauf erneuerte oder neu angelegte Beziehung wird nie angeboten. Ein
        leeres Template wird nicht als Request erneuert, sondern seine Beziehung wird zum Beenden angeboten ("leeres
        Template <Name>"). Ein leeres Template ohne Beziehung bekommt weder einen Request noch eine Frage.
      - Vor jeder Frage prüft das Skript den optionalen Scope TenantGovernance-Relationship.ReadWrite.All und die
        Beendigungsrolle. Fehlt etwas, erscheint genau eine Meldung mit Tenant, Konto, fehlender Voraussetzung und der
        Kandidatenliste; es wird nichts gefragt. Der Member bleibt Ready, und TerminationSkipped zählt die Kandidaten.
      - Die Frage erscheint einzeln je Beziehung, nie als "Ja zu allen". Sie zeigt ID, Member-FQDN und Tenant-ID,
        Grund mit fehlender Template-ID oder Namen des leeren Templates, policyId, Version, Erstellungsdatum
        (creationDateTime der Beziehung in UTC und Ortszeit; fehlt das Feld, "erstellt: nicht verfügbar"),
        Snapshot-Rollen und Anwendungen, Folge der Beendigung, Rollenabdeckung und gegebenenfalls den Hinweis, dass
        die letzte aktive Beziehung außer default betroffen ist. Der Zähler "Beenden n von m" steht je Zeile einmal. Zum
        Bestätigen muss der Operator die ersten 8 Zeichen der Beziehungs-ID eingeben; alles andere einschließlich
        Leerzeile bedeutet Nein. Nach jeder Ja-Antwort erfolgt die Beendigung sofort, außer eine Beziehung trägt die
        Delegationsrolle der Sitzung; diese wird zuletzt beendet.
      - Unter -WhatIf werden nur die Fragen aufgelistet. Mit -Confirm:$false oder in einer nicht interaktiven Sitzung
        fragt das Skript nichts, beendet nichts und meldet in einer WARNING, dass verwaiste Beziehungen gefunden wurden.
        Ohne ausdrückliches Ja wird nie etwas beendet; -Confirm:$false bedeutet hier nicht "ja".
      - Rolle zum Beenden (nur im Member, nur wenn ein Beenden bestätigt wurde): 'Tenant Governance Relationship
        Administrator', ersatzweise 'Global Administrator' (mit WARNING, einmal je Rolle und Tenant); 'Tenant Governance
        Administrator' genügt nicht. Hauptweg: Ein Master-Konto meldet sich per Delegation (GDAP) am Member an und trägt
        die Rolle im Claim wids, weil das Template der Beziehung sie gewährt (der bestehende Weg über idp, wids und ohne
        PIM bleibt unverändert; es gibt keine PIM-Abfrage, keine Aktivierung und keine zweite Anmeldung für die Rolle).
        Steht 'Tenant Governance Relationship Administrator' in wids, gilt sie ohne WARNING, auch wenn wids zusätzlich
        'Global Administrator' enthält. Die Rollen-ID kommt aus den Abfragen der Master-Sitzung (Anzeigename -> ID);
        kennt die Master-Sitzung sie nicht, meldet das Skript das in einer WARNING und greift auf 'Global Administrator'
        zurück. Fehlen beide Rollen im Token, werden alle Beziehungen nicht beendet (eine Meldung nennt Konto, Tenant und
        beide Rollen); Phase 2 bleibt davon unberührt. Ein Member-Konto mit Benutzerobjekt nimmt den Weg über PIM in
        derselben Reihenfolge (Relationship Administrator aktiv, berechtigt; Global Administrator aktiv, berechtigt, mit
        WARNING). Vor den Fragen liest es dafür nur PIM; aktiviert, erneuert oder neu angemeldet wird erst nach der
        ersten richtig getippten Bestätigung, und zwar mit genau einer weiteren Anmeldung, deren Token die Rolle des
        Members und die Rolle zum Beenden trägt. Die Rolle des Members ist dann schon aktiv, weil Requests und Annahme
        sie vorher brauchen; waren beide Rollen nur berechtigt, meldet sich der Member deshalb insgesamt zweimal neu an.
        Dauer und Erneuerung folgen denselben Regeln wie bei der Rolle des Members (-RoleActivationDurationMinutes,
        -RenewExpiringRole). Scheitert die Neuaktivierung nach einem Deaktivieren, ist der Member Failed ("Rolle
        deaktiviert, Neuaktivierung fehlgeschlagen"), und es wird nichts mehr gefragt oder beendet. Lässt sich die Rolle
        nicht bereitstellen, entfallen alle Beendigungen mit genau einer Meldung (TerminationSkipped).
      - Schutz vor Selbstaussperrung (Weg über Delegation): Die Rolle kommt aus einer Beziehung. Vor jedem Beenden
        prüft das Skript an den Snapshots der verbleibenden aktiven Beziehungen (auch der in diesem Lauf erneuerten),
        ob sie jede Rolle des Kontos noch gewähren. Täte das keine, wird diese Beziehung nicht beendet und der Grund
        genannt. Beziehungen, die eine solche Rolle gewähren, kommen zuletzt.
      - Unmittelbar vor dem Beenden liest das Skript die Templates der Gruppe und die Beziehungen des Members noch einmal
        im Master (nur lesend) und wiederholt die Auswahl der Rückfrage: Eine bestätigte Beziehung, die nicht mehr
        derselbe Fall ist (etwa weil ein leeres Template inzwischen Rollen hat, oder weil es zur policyId jetzt ein
        Template gibt), wird nicht beendet; lässt sich der Master nicht lesen, wird nichts beendet.
      - Beendet wird einzeln: PATCH /directory/tenantGovernance/governanceRelationships/{id} (v1.0) mit
        { "status": "terminated" }, danach prüft der Master mit Backoff, dass die Beziehung nicht mehr aktiv ist. Lehnt
        Graph ab, stehen HTTP-Status, error.code und error.message im Log, es gibt keinen Rückfall auf beta, und diese
        Beendigung gilt als fehlgeschlagen. Der Scope TenantGovernance-Relationship.ReadWrite.All ist im Member optional
        (nur das Beenden braucht ihn); fehlt er, stoppt nur das Beenden mit einer Meldung (Tenant, Konto, Scope).
      - Ergebnis: Terminated zählt beendete Beziehungen, TerminationFailed fehlgeschlagene PATCH- oder Prüfversuche,
        TerminationSkipped Beziehungen, die wegen fehlender Voraussetzung oder Selbstaussperrung nicht versucht wurden,
        und TerminationDeclined Beziehungen, die der Operator nicht bestätigt hat (Antwort Nein). Eine abgelehnte
        Beziehung lässt den Member Ready; die Zusammenfassung nennt sie als "nicht beendet".
        Ein fehlgeschlagener Beendigungsversuch macht den Member Failed (die IDs stehen in der Meldung); angelegte und
        angenommene Requests bleiben. Eine fehlende Voraussetzung ist kein Fehlschlag. Hat die Tenant-Gruppe keine
        Templates und gelang das Beenden, ist der Member Ready mit WARNING, dass die Gruppe keine Templates hat.
      - Prüfung nach dem Beenden: Nach der letzten Beendigung liest das Skript die aktiven Beziehungen des Members im
        Master erneut und nennt je beendeter Beziehung "Rollen, die weiterhin über aktive Beziehungen gewährt werden:
        <Liste>" und "Rollen, die entfallen sind: <Liste>". Die Prüfung beruht allein auf den Snapshots der
        verbleibenden aktiven Beziehungen, nicht auf den Rollenzuweisungen im Member; die Logzeile sagt das.

    Rolle je Tenant (Master und Member gleich, feste Reihenfolge, keine Rollenauswahl durch den Aufrufer):
      a. 'Tenant Governance Administrator' aktiv: verwenden.
      b. 'Tenant Governance Administrator' berechtigt (eligible): per PIM aktivieren (selfActivate).
      c. 'Global Administrator' aktiv: verwenden und warnen, dass auf Global Administrator zurückgegriffen wurde.
      d. 'Global Administrator' berechtigt: aktivieren und warnen, dass auf Global Administrator zurückgegriffen
         wurde.
      e. Keine der Rollen: Abbruch mit Konto, Tenant und beiden Rollennamen.
    Sind beide Rollen nur berechtigt, wird 'Tenant Governance Administrator' aktiviert. Die Rollen-IDs werden zur
    Laufzeit über den Anzeigenamen ermittelt.

    Aktivierungsdauer: Das Skript liest die PIM-Richtlinie einer Rolle nie. Ohne -RoleActivationDurationMinutes sendet
    selfActivate keine eigene Dauer (kein scheduleInfo); die Dauer legt der Tenant fest, und das Ende der entstehenden
    aktiven Zuweisung ergibt die Restlaufzeit. Verlangt der Tenant eine Dauer (HTTP 400 wegen der Dauer), stoppt der
    Tenant mit "Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben"; das Skript rät
    keinen Wert und wiederholt den Request nicht. Mit -RoleActivationDurationMinutes sendet es genau diese Dauer. Lehnt
    der Tenant sie mit ExpirationRule ab, nennt die Meldung die Antwort des Tenants, und der Tenant ist Failed.

    Restlaufzeit einer aktiven Rolle (Master und Member gleich): Das Log nennt sie ("bereits aktiv, Restlaufzeit N
    Minuten"); die Konsole zeigt nach jeder Rollenauflösung "Restlaufzeit N min (begrenzt durch: Rolle|Token)". Sie
    ergibt sich aus dem spätesten Ende (endDateTime) aller aktiven Zuweisungen der Rolle; eine Zuweisung
    ohne Ende macht die Rolle unbefristet. Bleiben weniger als 15 Minuten, kann das Skript die Rolle vor dem ersten
    Governance-Aufruf erneuern, aber nur mit -RenewExpiringRole (Standard: aus):
      - Nur wenn die aktive Zuweisung per PIM aktiviert wurde (assignmentType 'Activated'). Eine direkt zugewiesene
        ('Assigned') oder nicht erkennbare Zuweisung erneuert es nicht; es stoppt mit einer klaren Meldung.
      - Liegt der Beginn der Aktivierung weniger als 5 Minuten zurück, erlaubt PIM das Deaktivieren noch nicht: Das
        Skript stoppt mit der Wartezeit und deaktiviert nichts.
      - Ohne -RenewExpiringRole deaktiviert das Skript nie eine Rolle: Es stoppt mit dem Hinweis, die Rolle im Entra
        Admin Center zu deaktivieren und das Skript erneut zu starten (es aktiviert die Rolle dann selbst), oder
        -RenewExpiringRole anzugeben.
      - Mit -RenewExpiringRole sendet es selfDeactivate, wartet, bis die aktive Zuweisung verschwunden ist, und sendet
        dann selfActivate (ohne eigene Dauer oder mit -RoleActivationDurationMinutes), mit der Begründung und den
        Ticketangaben. Eine Ablehnung durch die Richtlinie des Tenants (ExpirationRule, MfaRule, Genehmigung), eine
        verlangte Dauer oder eine fehlende Berechtigung (eligible) zeigt sich erst hier. selfExtend wird nicht
        verwendet: Das Verlängern einer aktivierten Rolle braucht einen Administrator.
      - Danach folgt die zweite Anmeldung mit demselben Konto; die Rolle muss im Claim wids des neuen Tokens stehen.
        Das Log nennt "Rolle erneuert: Restlaufzeit vorher N Minuten, aktiviert für M Minuten" (M ergibt sich aus der
        neuen aktiven Zuweisung).
      - Gelingt selfDeactivate und scheitert die Neuaktivierung, ist der Tenant Failed ("Rolle deaktiviert,
        Neuaktivierung fehlgeschlagen") und die Rolle nicht mehr aktiv. Bei einem Member läuft der Stapel mit dem
        nächsten weiter; beim Master endet der Lauf wie bei jedem Master-Fehler vor dem ersten Member.
      - Unter -WhatIf nennt das Log nur, was geschehen würde; der Tenant ist dann Planned.

    Anmeldung mit einem Master-Konto im Member (Delegation, GDAP): Ein Master-Konto hat im Member kein Benutzerobjekt;
    seine Rolle kommt über eine Gruppe des Masters, die der Snapshot der Beziehung nennt. /me und die PIM-Abfragen
    scheitern dort mit HTTP 400 ("Current authenticated context is not valid for this request ... /me requires a
    signed-in user"). Deshalb prüft das Skript im Member zuerst das Token (Claim wids), bevor ein Aufruf erfolgt:
      - Stammt das Konto laut Claim idp aus dem Master-Tenant und enthält der Claim wids die Rolle 'Tenant Governance
        Administrator', wird sie verwendet; sonst 'Global Administrator', mit WARNING (feste Reihenfolge wie sonst).
        Die Rollen-IDs hat die Master-Sitzung aus ihren Abfragen gemerkt (PIM-Zuweisungen des Master-Kontos,
        Snapshots der Beziehungen, Policy Templates; Anzeigename -> ID). Es gibt keine fest hinterlegten IDs.
      - Auf diesem Weg über das Token gibt es kein /me, keine PIM-Abfrage, keine Aktivierung, keine zweite Anmeldung
        und kein Rollenende: Die Restlaufzeit zählt allein am Token (Claim exp, mindestens 15 Minuten, begrenzt durch:
        Token). RoleActivated ist $false, RoleUsed nennt "<Rolle> (Delegation)", und das Log nennt "Rolle über
        Delegation im Token, Restlaufzeit N Minuten (begrenzt durch: Token)". Danach folgt wie sonst genau ein
        Lesezugriff auf die Tenant-Governance-API.
      - Erkennt das Token das Konto nicht als Master-Konto (kein idp des Masters) oder kennt die Master-Sitzung die
        ID der Rolle nicht, läuft die PIM-Abfrage wie üblich an, und /me ist der erste Aufruf. Lehnt Graph ihn mit HTTP
        400 ab, gilt dieselbe Rolle aus dem Token, falls sie dort steht (ein abgelehnter Aufruf mehr). Steht keine der
        beiden Rollen im Token, stoppt der Member mit "Das Konto ist ein delegierter Administrator ohne
        Benutzerobjekt und hat die Rolle nicht im Token. Gruppenmitgliedschaft im Master und die Rolle im Template
        prüfen."; das Log nennt dann die Rollen-IDs im Token.
      - Jedes andere Konto, auch ein Gast eines anderen Tenants, nimmt unverändert den Weg über PIM, auch wenn seine
        Rolle schon im Token steht (dann zählt auch das Ende der Rolle). Ein Gast des Masters mit Benutzerobjekt ist
        am Token nicht von einem delegierten Administrator zu unterscheiden; hat er die Rolle schon im Token, gilt er als
        Master-Konto (ohne Rollenende und ohne Erneuerung).

    Konsolenausgabe: Reine Darstellung; die Abläufe, die Meldungen der Logdatei und die Ergebnisobjekte bleiben gleich.
      - Banner: Jede Phase beginnt mit einer Zeile "╔══ TITEL ═══": VORBEREITUNG, PHASE 1 · MASTER, PHASE 2 · TEMPLATES,
        MEMBER n von N · <FQDN> (<Modus>) und zuletzt ZUSAMMENFASSUNG. Innerhalb eines Members folgen leichtere Zeilen
        "╔═ TITEL ═══" für ABGLEICH, REQUESTS, ANNAHME, PRÜFUNG und BEENDEN. Die Einrückung folgt der Ebene: Master 0,
        Member 1, je Template 2; Zähler wie "Member 2 von 5" und "Template 1 von 3" stehen im Banner und in den Zeilen.
      - Symbole: ✔ erledigt, ✖ Fehler (Level ERROR), ▲ Warnung (Level WARN), ● Information, → Aktion, ? wartet auf den
        Operator. Eine WARN-Zeile erscheint als Zeile mit ▲ in der Konsole, nicht mehr im Warnstrom von PowerShell.
        Ohne Unicode steht statt des Symbols ein ASCII-Kürzel ([OK] [FEHLER] [WARN] [INFO] [>] [?]), Banner und Rahmen
        bestehen aus + = - |, und es gibt keine Farben. Das gilt bei umgeleiteter Ausgabe (nur bei der Konsole), mit
        gesetztem NO_COLOR, mit TERM=dumb, auf einem Host, der die Zeichen nicht sicher darstellt (erlaubt: ConsoleHost und
        Visual Studio Code Host), und unter Linux und macOS, wenn die Ausgabekodierung die Zeichen nicht abbildet.
      - Anmeldung: Vor jeder interaktiven Anmeldung steht eine hervorgehobene Zeile (schwarz auf gelb) mit dem Tenant,
        der Kontoart, die der Operator wählen soll (Master: Konto des Master-Tenants; Member: Konto des Members oder
        Master-Konto über Delegation; zweite Anmeldung: dasselbe Konto wie zuvor), und dem Hinweis, dass das Fenster
        hinter anderen Fenstern liegen kann. Das Skript übergibt weiterhin keine Kontovorgabe.
      - Annahme: Vor der Rückfrage zeigt ein Rahmen den Snapshot: Template mit Version, je Rollenzuweisung die Rollen und
        die Gruppe (Anzeigename; fehlt er, die ID, sonst "(unbekannt)"), die Anwendungen und eine Zeile, dass die Annahme
        dem Master diese Rollen im Member-Tenant gewährt. Danach folgt die Rückfrage (ShouldProcess); ihren Text und ihr
        Menü erzeugt der Host, das Skript ändert sie nicht.
      - Restlaufzeit: Nach jeder Rollenauflösung steht "Restlaufzeit N min (begrenzt durch: Rolle|Token)".
      - Zusammenfassung: eine farbige Tabelle je Member (Status, Created, Renewed, Current, Orphans, Terminated,
        TerminationSkipped, Abgelehnt, Dauer), je abgelehnter Beziehung eine Zeile "<Member>: nicht beendet (Antwort
        Nein): <Beziehung>" und die Zeile "Anmeldungen: N (Master a, Member b)". Davor nennt die Schlusszeile "Phasen
        abgeschlossen: <Schritte>. Ergebnis: <Anzahl je Status>." nur die Schritte, die tatsächlich liefen (Abgleich,
        Requests, Annahme, Beenden). Das Skript liefert danach dieselben Ergebnisobjekte wie zuvor.
      - Einzelheiten: Zeilen, die eine kürzere Zeile ersetzt (Lesezugriffe, Rollen im Token, die Tabelle des
        Template-Plans, die lange Zeile zum Rückfall auf beta) stehen in der Logdatei; auf der Konsole erscheinen sie nur
        mit -Diagnostic, gedämpft. Der Rückfall auf beta erscheint auf der Konsole einmal je Lauf als eine kurze Zeile
        ("Request über beta angelegt ...").
      - Logdatei (-LogPath): Klartext (UTF-8) ohne Farb-, Rahmen- und Symbolzeichen. Sie enthält dieselben Zeilen wie
        bisher und die neuen; ein Banner steht als "=== TITEL ===" (Schritt: "--- TITEL ---").

    Sitzungen: Die Master-Sitzung bleibt für den gesamten Lauf offen. Eine Member-Sitzung bleibt von der ersten
    Anmeldung bis zum Ende oder Fehlschlag dieses Members offen.

.PARAMETER GoverningTenantFqdn
    Pflicht. FQDN (oder Tenant-GUID) des Masters.

.PARAMETER GovernedTenantFqdn
    Ein oder mehrere Member-Tenants (FQDN oder Tenant-GUID). Pflicht, wenn -ConfigurationPath fehlt. Zusammen mit
    -ConfigurationPath wählt der Parameter Member aus der Konfiguration aus. Höchstens 20 Member je Lauf.

.PARAMETER ConfigurationPath
    Optional. Pfad der governanceRelationships.json des Masters. Alle tenantPrimaryDomain-Einträge der Gruppen
    tenantGroup* (ohne Doppelte) sind dann die Member. governanceTenantPrimaryDomain muss zu -GoverningTenantFqdn
    passen; sonst endet der Lauf vor jeder Anmeldung. Die Gruppen tenantGroupBank, tenantGroupInhouse und
    tenantGroupResource bestimmen das Template-Präfix des Members (Bnk, Atr, Rss) für die Template-Ermittlung. Ein
    Member wird über tenantPrimaryDomain (ohne Beachtung der Groß-/Kleinschreibung) oder, falls der Eintrag eine
    tenantId trägt, über die Tenant-ID gefunden. Nur mit diesem Parameter läuft Phase 2 (Template-Ermittlung, Request und
    Annahme); ohne ihn entfällt sie, und es läuft nur Phase 1.

.PARAMETER EngineModulePath
    Optional. Ordner des gebauten Moduls oder Pfad der AzureApiEngine.psd1 (Standard: Ordner AzureApiEngine neben
    dem Skript). Das gebaute Modul stellt Lennart bereit. Der Ordner muss AzureApiEngine.dll,
    Microsoft.Identity.Client.dll und Microsoft.IdentityModel.Abstractions.dll enthalten. Das Skript baut oder lädt
    nichts herunter. Heruntergeladene Dateien vorher mit Unblock-File freigeben.

.PARAMETER RoleActivationDurationMinutes
    Optional (Bereich 1 bis 1440), kein Standardwert. Ohne Angabe sendet das Skript beim Aktivieren oder Erneuern einer
    Rolle keine eigene Dauer (selfActivate ohne scheduleInfo): Die Dauer legt der Tenant fest, und das Ende der
    entstehenden aktiven Zuweisung bestimmt die Restlaufzeit (Log: "Aktivierungsdauer: keine Vorgabe ..."). Verlangt der
    Tenant eine Dauer (HTTP 400 wegen der Dauer), stoppt er mit "Das Tenant verlangt eine Aktivierungsdauer;
    -RoleActivationDurationMinutes angeben"; das Skript rät keinen Wert. Mit Angabe sendet es genau diese Dauer
    (scheduleInfo mit expiration AfterDuration; Log: "Aktivierungsdauer: N Minuten (Vorgabe des Operators)"). Lehnt der
    Tenant sie mit ExpirationRule ab (Höchstdauer der PIM-Richtlinie oder Ende der Berechtigung), nennt die Meldung die
    Antwort des Tenants, und der Tenant ist Failed; das Skript wiederholt den Request nicht und kürzt die Dauer nicht.
    Das Skript liest die PIM-Richtlinie nie. Je Tenant müssen nach Anmeldung und Rolle mindestens 15 Minuten bleiben;
    eine Vorgabe von höchstens 15 Minuten stoppt den Tenant, bevor etwas aktiviert oder deaktiviert wird, weil sie die
    Prüfung nach der Anmeldung nie bestehen würde. Ohne Wirkung, wenn die Rolle aktiv ist und genügend Zeit hat.

.PARAMETER RoleActivationJustification
    Optional. Begründungstext für die PIM-Aktivierung (Pflichtfeld bei aktivierter Justification-Regel).

.PARAMETER RoleActivationTicketNumber
    Optional. Ticketnummer für die PIM-Aktivierung, falls die PIM-Richtlinie Ticketing verlangt.

.PARAMETER RoleActivationTicketSystem
    Optional. Ticketsystem für die PIM-Aktivierung, falls die PIM-Richtlinie Ticketing verlangt.

.PARAMETER RenewExpiringRole
    Optional (Schalter, Standard: aus). Erlaubt dem Skript, eine aktive, per PIM aktivierte Rolle mit weniger als
    15 Minuten Restlaufzeit selbst zu erneuern: selfDeactivate, warten, selfActivate (siehe Restlaufzeit einer aktiven
    Rolle). Ohne den Schalter deaktiviert das Skript nie eine Rolle; es stoppt mit dem Hinweis, die Rolle im Entra
    Admin Center zu deaktivieren und das Skript erneut zu starten. Die Neuaktivierung nutzt -RoleActivationDurationMinutes,
    falls angegeben, sonst keine eigene Dauer; verlangt der Tenant eine Dauer, scheitert sie erst nach dem Deaktivieren
    ("Rolle deaktiviert, Neuaktivierung fehlgeschlagen"). Wer das vermeiden will, gibt -RoleActivationDurationMinutes
    mit an. Ohne Wirkung, wenn die Rolle nicht oder noch lange aktiv ist.

.PARAMETER TimeoutMinutes
    Optional (Standard 10). Wartezeit je Wartevorgang in Minuten: auf die Sichtbarkeit der Einladung im Master, in Phase 2
    auf die Sichtbarkeit der angelegten Requests im Member und auf die aktive Beziehung im Master (Backoff 2, 4, 8, 16,
    danach 30 Sekunden).

.PARAMETER LogPath
    Optional. Pfad einer Logdatei (UTF-8, Zeitstempel in UTC, wird fortgeschrieben); das Verzeichnis muss
    existieren. Ohne Angabe erfolgt nur die Konsolenausgabe. Die Datei ist Klartext ohne Farb-, Rahmen- und
    Symbolzeichen und enthält niemals Tokens.

.PARAMETER Diagnostic
    Optional (Schalter, Standard: aus). Zeigt auf der Konsole auch die Detailzeilen, die sonst nur in der Logdatei stehen
    (gedämpft): die Lesezugriffe, die Rollen im Token, die Tabelle des Template-Plans, die lange Zeile zum Rückfall auf
    beta mit der Antwort von v1.0 und die ausführlichen Zeilen, die eine kürzere Konsolenzeile ersetzt. Ändert weder den
    Ablauf noch die Logdatei noch die Ergebnisse.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn = 'master001.onmicrosoft.com'
        GovernedTenantFqdn  = 'member001.onmicrosoft.com'
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params

    Ein Member: Anmeldung am Master und Rolle, danach Member-Anmeldung, Einladung und Bestätigung im Master.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn = 'bankenit00003681e06.onmicrosoft.com'
        ConfigurationPath   = '.\governanceRelationships\bankenit00003681e06.onmicrosoft.com\governanceRelationships.json'
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params -WhatIf

    Alle Member der Konfiguration. Mit -WhatIf erfolgen nur Anmeldungen und lesende Aufrufe. Eine nur berechtigte
    Rolle wird nicht aktiviert, eine bald ablaufende nicht erneuert, und es wird keine Einladung gesendet; der Member
    ist dann Planned. Eine vorhandene gültige Einladung wird im Master bestätigt. Die Template-Ermittlung liest die
    Templates der Tenant-Gruppen im Master und gibt je Member eine Tabelle aus; der Abgleich nennt, welche Requests
    angelegt würden (Status Planned), und ein Member ohne anstehende Requests ist Ready. Es werden keine Requests
    angelegt oder angenommen. Ist die Master-Rolle nur berechtigt oder muss sie erneuert werden, sind Modus,
    Einladungseinstellung und Templates nicht verlässlich lesbar: Alle Member sind Planned (ein Member ohne eindeutige
    Tenant-Gruppe Failed), und kein Member wird angemeldet.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn = 'bankenit00003681e06.onmicrosoft.com'
        ConfigurationPath   = '.\governanceRelationships\bankenit00003681e06.onmicrosoft.com\governanceRelationships.json'
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params -Confirm:$false

    Alle Member der Konfiguration: Einladung (falls nötig), Abgleich, Requests, Annahme und Prüfung der Beziehungen. Mit
    -Confirm:$false entfällt die Rückfrage vor jeder Annahme; ohne die Angabe fragt das Skript bei jedem Request nach.
    Verwaiste und leere Beziehungen werden dann nicht beendet: Mit -Confirm:$false fragt das Skript nicht nach und
    meldet sie nur in einer WARNING. Ohne die Angabe fragt es je Beziehung nach (Vorgabe Nein) und beendet nur nach einem
    ausdrücklichen Ja, zuletzt, nachdem alle Requests angelegt, angenommen und geprüft sind.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn           = 'master001.onmicrosoft.com'
        GovernedTenantFqdn            = 'member001.onmicrosoft.com', 'member002.onmicrosoft.com'
        EngineModulePath              = 'C:\Tools\AzureApiEngine'
        RoleActivationDurationMinutes = 120
        RoleActivationJustification   = 'Governance-Handshake CID-2606'
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params

    Zwei Member, ein Modulordner an anderer Stelle und eine Vorgabe von 120 Minuten für die PIM-Aktivierung. Ohne die
    Angabe sendet das Skript keine Dauer, und der Tenant legt sie fest.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn           = 'master001.onmicrosoft.com'
        GovernedTenantFqdn            = 'member001.onmicrosoft.com'
        RenewExpiringRole             = $true
        RoleActivationDurationMinutes = 60
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params

    Läuft eine per PIM aktivierte Rolle in weniger als 15 Minuten ab, deaktiviert das Skript sie und aktiviert sie für
    60 Minuten neu. Ohne -RenewExpiringRole stoppt es stattdessen mit dem Hinweis, die Rolle im Entra Admin Center zu
    deaktivieren und das Skript erneut zu starten.

.EXAMPLE
    $params = @{
        GoverningTenantFqdn = 'master001.onmicrosoft.com'
        GovernedTenantFqdn  = 'member001.onmicrosoft.com'
        LogPath             = '.\handshake.log'
    }
    .\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params -Diagnostic

    Die Konsole zeigt auch die Detailzeilen (Lesezugriffe, Rollen im Token, Tabelle des Template-Plans). Die Logdatei
    enthält sie in jedem Fall. Mit gesetztem NO_COLOR oder bei umgeleiteter Ausgabe erscheint die Konsolenausgabe ohne
    Farben und mit ASCII-Kürzeln ([OK] [FEHLER] [WARN] [INFO] [>] [?]).

.INPUTS
    Keine Pipeline-Eingabe.

.OUTPUTS
    Je Member ein Objekt mit Member, Status (Invited, Ready, Failed, Planned), Mode, InvitationId, InvitationReused,
    RoleUsed (bei einem Master-Konto, das die Rolle über Delegation im Token trägt, mit dem Zusatz " (Delegation)"),
    RoleActivated (das Skript hat die Rolle aktiviert oder erneuert), Duration, DurationSeconds und Message
    sowie Templates (die ermittelten verwalteten Templates mit Id, DisplayName, Version, Tier, Part, RoleCount und
    ApplicationCount; leer ohne
    -ConfigurationPath) und TemplateCount (deren Anzahl) sowie den Zählwerten von Phase 2: Created (neu angelegte
    Beziehungen), Renewed (erneuerte), Current (aktuelle, auch bei abgelehntem Request wegen einer bestehenden aktiven
    Beziehung), Pending (offene Requests), Orphans und Empty (gemeldete verwaiste und leere Beziehungen), Terminated
    (beendete Beziehungen: im Master nicht mehr aktiv), TerminationFailed (fehlgeschlagene PATCH- oder Prüfversuche),
    TerminationSkipped (wegen fehlender Voraussetzung oder Selbstaussperrung übersprungene Beziehungen) und
    TerminationDeclined (vom Operator abgelehnte Beziehungen). Created und
    Renewed zählen erst, wenn die Beziehung im Master mit der erwarteten Version aktiv ist; alle neun sind 0, wenn
    Phase 2 nicht lief. Status Ready heißt mit -ConfigurationPath: alle Beziehungen sind hergestellt und geprüft; ein
    gescheitertes Beenden macht den Member Failed (RoleUsed nennt dann auch die Rolle zum Beenden: "<Rolle>; Beenden:
    <Rolle>").
    Die Standardansicht zeigt Member, Status, InvitationId und Duration; alle Eigenschaften stehen im Objekt. Der
    Exitcode ist 1, wenn mindestens ein Member Failed ist. Fehler vor dem ersten Member (Master) beenden das Skript mit
    einer Ausnahme.

.NOTES
    Voraussetzungen:
      - PowerShell 7.6 oder neuer, gestartet mit pwsh.exe (die AzureApiEngine ist für .NET 10 gebaut). Die Zeile
        #Requires -Version 7.6 stoppt jede andere Version. Windows PowerShell 5.1 (powershell.exe) wird nicht
        unterstützt.
      - Der gebaute Modulordner der AzureApiEngine (siehe -EngineModulePath); Lennart stellt ihn bereit. Er wird
        nicht mitgeliefert, gebaut oder heruntergeladen.
      - Die TenantGovernance- und PIM-Berechtigungen sind je Tenant vorab von Atruvia mit Administratoreinwilligung
        bereitgestellt. Das Skript fordert keine Einwilligung an und erteilt keine. Fehlt ein Scope im Token,
        stoppt es mit einer Meldung, die Tenant, Konto und Scope nennt.
      - Die Rolle 'Tenant Governance Administrator' oder 'Global Administrator' im Master und im jeweiligen Member,
        aktiv oder in PIM berechtigt (direkt oder über eine rollenzuweisbare Gruppe). Im Member kann ein Master-Konto
        die Rolle stattdessen über Delegation tragen (Mitglied einer Master-Gruppe, der das Template der aktiven
        Beziehung die Rolle im Member gewährt).
      - Im Master müssen Einladungen aktiviert sein (canReceiveInvitations = true, Standard: aus). Das Skript liest
        die Einstellung nur.
      - Zum Beenden verwaister und leerer Beziehungen: in jedem Member die Rolle 'Tenant Governance Relationship
        Administrator', ersatzweise 'Global Administrator'; 'Tenant Governance Administrator' genügt nicht (Lennart: keine
        Alternative). Der Hauptweg ist ein Master-Konto, das die Rolle über Delegation im Token trägt, weil das Template
        der Beziehung sie gewährt. Dazu der optionale Scope TenantGovernance-Relationship.ReadWrite.All.

    Berechtigungen (delegiert, Standard-Scope https://graph.microsoft.com/.default; keine App-Registrierung, kein
    Secret):
      Master  TenantGovernance-Setting.Read.All, TenantGovernance-Invitation.Read.All,
              TenantGovernance-Relationship.Read.All, TenantGovernance-Request.ReadWrite.All,
              TenantGovernance-PolicyTemplate.Read.All, RoleEligibilitySchedule.Read.Directory,
              RoleAssignmentSchedule.ReadWrite.Directory, User.Read
      Member  TenantGovernance-Invitation.ReadWrite.All, TenantGovernance-Request.ReadWrite.All,
              RoleEligibilitySchedule.Read.Directory, RoleAssignmentSchedule.ReadWrite.Directory, User.Read
              (TenantGovernance-Request.ReadWrite.All dient in Phase 2 dem Anlegen der Requests im Master, dem Lesen
              der Requests im Master und im Member und der Annahme im Member. Die Template-Ermittlung braucht im
              Master nur TenantGovernance-PolicyTemplate.Read.All; es kommt kein Scope hinzu. Die PIM-Richtlinie
              einer Rolle liest das Skript nie; dafür gibt es keinen Scope.)
      Member, optional  TenantGovernance-Relationship.ReadWrite.All (nur zum Beenden einer Beziehung). Fehlt er, schlägt
              die Anmeldung nicht fehl; erst ein bestätigtes Beenden stoppt mit einer Meldung (Tenant, Konto, Scope).

    Anmeldungen je Tenant (interaktiv, Browser):
      - Rolle vor der ersten Anmeldung bereits aktiv (und mit mindestens 15 Minuten Restlaufzeit): 1 Anmeldung je
        Tenant.
      - Rolle durch das Skript aktiviert oder erneuert: 2 Anmeldungen je Tenant. Nach einer Aktivierung enthält das
        gehaltene Token die Rolle nicht im Claim wids; die zweite Anmeldung mit demselben Konto liefert ein Token mit
        der Rolle. Nach einer Erneuerung stammt das gehaltene Token aus der alten Aktivierung; die zweite Anmeldung
        liefert ein Token für die neue Laufzeit. Dasselbe gilt, wenn eine aktive Rolle im gehaltenen Token fehlt.
        Maßgeblich ist allein der Claim wids, nie der Zeitpunkt der Ausstellung. Ein anderes Konto, ein anderer
        Tenant oder eine auch danach fehlende Rolle stoppt den Tenant (Failed).
      - Master-Konto im Member (Delegation): 1 Anmeldung, ohne Aktivierung und ohne zweite Anmeldung; die Rolle
        steht schon im Token (auch die Rolle zum Beenden einer Beziehung).
      - Ein bestätigtes Beenden über PIM: Die Rolle zum Beenden wird mit der Rolle des Members aktiviert; für beide
        folgt genau eine zweite Anmeldung (ein Token trägt beide Rollen im Claim wids). Braucht nur die Rolle zum
        Beenden ein neues Token (die Rolle des Members steht schon im gehaltenen Token) und scheitert die zweite
        Anmeldung, bleibt das gehaltene Token, und nur das Beenden entfällt.
      Beispiel: Ein Master und ein Member, in beiden nur berechtigt: 4 Anmeldungen.

    Token und Rollenlaufzeit: Tokens werden nicht erneuert. Vor jedem Member wird die Restlaufzeit des
    Master-Tokens geprüft, nach der Anmeldung eines Members die des Member-Tokens (jeweils Claim exp) zusammen mit
    dem Ende der aktiven Rolle; bei mehreren aktiven Zuweisungen derselben Rolle zählt das späteste Ende (eine
    Zuweisung ohne Ende begrenzt nicht). Läuft eine per PIM aktivierte Rolle schon bei der Vorbereitung in weniger als
    15 Minuten ab, erneuert das Skript sie nur mit -RenewExpiringRole (siehe Rolle je Tenant); ohne den Schalter stoppt
    es und deaktiviert nichts. Bleiben nach Anmeldung und Rolle weniger als
    15 Minuten, wird dieser Member abgebrochen; ist es das Master-Token, trifft das alle noch offenen Member, und
    sie sind in einem neuen Lauf zu bearbeiten.

    API-Versionen:
      Alle Aufrufe nutzen Microsoft Graph v1.0 (einschließlich der PIM-Endpunkte
      roleAssignmentScheduleInstances/filterByCurrentUser, roleEligibilityScheduleInstances/filterByCurrentUser
      und roleAssignmentScheduleRequests (selfActivate und, nur mit -RenewExpiringRole, selfDeactivate),
      governancePolicyTemplates für die Template-Ermittlung sowie
      governanceRequests für Anlegen, Lesen und Annahme und governanceRelationships für das Lesen im Master und, nur nach
      einem bestätigten Beenden, für PATCH { "status": "terminated" } im Member). Einzige Ausnahme: Scheitert das Anlegen
      eines Requests mit
      v1.0, folgt genau ein Versuch mit beta (POST .../beta/directory/tenantGovernance/governanceRequests mit
      governancePolicyTemplate@odata.bind und der beta-URL des Templates; Entscheidung Lennart). Der Rückfall wird als
      WARN protokolliert (Logdatei; die Konsole zeigt dazu einmal je Lauf die Zeile "Request über beta angelegt", die
      Einzelheiten des Fehlers von v1.0 nur mit -Diagnostic); es gibt keine weiteren Beta-Aufrufe (das Beenden hat
      keinen Rückfall auf beta).

    Grenzen:
      - Phase 2 legt Requests an, nimmt sie an und prüft die Beziehungen und beendet zuletzt die bestätigten verwaisten
        und leeren Beziehungen (siehe "Beenden verwaister und leerer Beziehungen"). Eine veraltete Beziehung (Stale) wird
        nur über einen neuen Request erneuert, nie beendet; OtherGroup, default und addOnTenant werden nie beendet.
      - Das Beenden gibt es nur nach einem ausdrücklichen Ja; mit -Confirm:$false, unter -WhatIf und in einer nicht
        interaktiven Sitzung wird nichts beendet. Es läuft nur, wenn Anlegen, Annahme und Prüfung der Requests ohne
        Problem endeten, und nur mit dem optionalen Scope und der Rolle zum Beenden. Ob das Konto Mitglied der Gruppe ist,
        die die Rolle erhält, prüft das Skript nicht (der Schutz vor Selbstaussperrung rechnet nur mit den Snapshots).
      - Angenommen werden nur Requests, die dieser Lauf angelegt hat. Besteht für ein Template schon ein offener Request
        (PendingRequest), legt das Skript keinen weiteren an und nimmt den offenen nicht an; der Member ist dann Failed,
        bis der Request im Member bearbeitet wurde oder abgelaufen ist.
      - Das Anlegen der Requests bricht beim ersten Fehler ab (weitere Aufrufe würden mit hoher Wahrscheinlichkeit
        ebenfalls scheitern und den Schutzschalter der Engine öffnen); bereits angelegte Requests werden noch
        angenommen und geprüft. Ein leeres Template ohne Beziehung (weder Rollenzuweisungen noch Anwendungen) wird nicht
        angefordert.
      - Vor dem ersten Schreibzugriff von Phase 2 müssen beide Tokens noch mindestens 5 Minuten gelten.
      - Die Template-Ermittlung verwaltet nur Namen der Form <Präfix>-Tier<n>-<nn>. Altnamen wie Bnk-Tier0-Global
        gelten als nicht verwaltet (Warnung 'Nicht verwaltet'), auch wenn New-GovernancePolicyTemplate.ps1 sie
        mitverwaltet. Assignments in der Tabelle zählt die Einträge von delegatedAdministrationRoleAssignments
        (Rollenzuweisungen), Applications die von multiTenantApplicationsToProvision.
      - Die PIM-Aktivierung unterstützt direkte und gruppenbasierte Entra-Rollenberechtigungen
        (unifiedRoleAssignmentScheduleRequest, selfActivate). Verlangt die PIM-Richtlinie eine Genehmigung
        (PendingApproval) oder einen zusätzlichen Authentifizierungskontext, bricht das Skript mit einem Hinweis
        ab. Am Ende des Laufs deaktiviert das Skript keine Rolle; deaktiviert wird nur im Rahmen der Erneuerung einer bald
        ablaufenden, per PIM aktivierten Rolle mit -RenewExpiringRole (selfDeactivate, danach selfActivate).
      - Das Skript liest die PIM-Richtlinie nie (weder die maximale Aktivierungsdauer noch Genehmigung, Ticket oder
        Authentifizierungskontext). Ohne -RoleActivationDurationMinutes sendet selfActivate keine Dauer (kein
        scheduleInfo); ob der Tenant das annimmt, ist nur live zu klären. Lehnt er es wegen der Dauer ab, stoppt der
        Tenant mit einem Hinweis, und das Skript rät keine Dauer.
      - Wiederholt werden nur HTTP 429, "Group <id> does not exist", HTTP 404 beim Lesen von Einladungen und
        Requests (Propagation) und einmalig HTTP 403 nach einer Rollenaktivierung (Backoff 4, 8, 16, danach
        30 Sekunden, höchstens 7 Versuche). HTTP 502, 503 und 504 werden nicht wiederholt; Retry-After wird nicht
        ausgewertet. Öffnet die Engine ihren Schutzschalter (Circuit Breaker), schlägt der Member fehl.
      - Höchstens 20 Member je Lauf. Eine unbeaufsichtigte Ausführung gibt es nicht.
      - Master-Konto im Member (Delegation): Nur live zu klären sind der Inhalt des Claims wids eines delegierten
        Tokens, der Claim idp, und ob die Tenant-Governance-API Lesezugriff und Annahme (PATCH) mit einem delegierten
        Global Administrator zulässt. Eine Rolle erkennt das Skript nur, wenn die Master-Sitzung ihre ID ermitteln
        konnte (sonst nennt das Log die Rollen-IDs im Token).
      - Beenden: Nur live zu klären sind der Body und der Statuscode von PATCH { "status": "terminated" }, ob ein
        delegierter Global Administrator eine Beziehung beenden darf, wie lange die Propagation im Master dauert, ob die
        Rolle im Member nach dem Beenden verschwindet (das hängt davon ab, ob die beendete Beziehung sie gewährte) und
        was eine zusätzliche Rollen-ID im Token eines delegierten Kontos bedeutet, die das Skript nicht kennt.

    Sicherheit:
      - Tokens werden nie gespeichert, protokolliert oder in Fehlertexte übernommen.
      - Außer Microsoft Graph wird nur der öffentliche Metadatenendpunkt von login.microsoftonline.com abgefragt
        (FQDN zu Tenant-ID, ohne Anmeldedaten).
      - Die Logdatei enthält Tenant-FQDNs, Tenant-IDs, Einladungs- und Request-IDs, Template-Namen, angemeldete
        Konten und ggf. PIM-Ticketangaben, aber niemals Tokenwerte oder Bearer-Header. Jede Konsolenzeile läuft wie jede
        Zeile der Logdatei durch denselben Filter, der Bearer- und JWT-Werte entfernt.
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $GoverningTenantFqdn,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string[]] $GovernedTenantFqdn,

    [Parameter()]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $ConfigurationPath,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $EngineModulePath = (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'),

    [Parameter()]
    [ValidateRange(1, 1440)]
    [int] $RoleActivationDurationMinutes,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $RoleActivationJustification = 'Automatisierter Governance-Handshake (Invoke-GovernanceHandshake.ps1)',

    [Parameter()]
    [string] $RoleActivationTicketNumber = '',

    [Parameter()]
    [string] $RoleActivationTicketSystem = '',

    [Parameter()]
    [switch] $RenewExpiringRole,

    [Parameter()]
    [ValidateRange(1, 240)]
    [int] $TimeoutMinutes = 10,

    [Parameter()]
    [string] $LogPath = '',

    [Parameter()]
    [switch] $Diagnostic
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Microsoft Graph v1.0 (auch für die PIM-Prüfung und -Aktivierung). Einzige Ausnahme: der einmalige Rückfall auf beta,
# wenn das Anlegen eines Governance Requests mit v1.0 fehlschlägt (New-GovernanceRequest; Entscheidung Lennart).
$script:GraphV1 = 'https://graph.microsoft.com/v1.0'
$script:GraphBeta = 'https://graph.microsoft.com/beta'
$script:InvitationsEndpoint = "$($script:GraphV1)/directory/tenantGovernance/governanceInvitations"
$script:RelationshipsEndpoint = "$($script:GraphV1)/directory/tenantGovernance/governanceRelationships"
$script:SettingsEndpoint = "$($script:GraphV1)/directory/tenantGovernance/settings"
$script:MeEndpoint = "$($script:GraphV1)/me"
$script:RoleAssignmentInstancesEndpoint = "$($script:GraphV1)/roleManagement/directory/roleAssignmentScheduleInstances/filterByCurrentUser(on='principal')"
$script:RoleEligibilityInstancesEndpoint = "$($script:GraphV1)/roleManagement/directory/roleEligibilityScheduleInstances/filterByCurrentUser(on='principal')"
$script:RoleAssignmentRequestsEndpoint = "$($script:GraphV1)/roleManagement/directory/roleAssignmentScheduleRequests"
$script:PolicyTemplatesEndpoint = "$($script:GraphV1)/directory/tenantGovernance/governancePolicyTemplates"
$script:RequestsEndpoint = "$($script:GraphV1)/directory/tenantGovernance/governanceRequests"
$script:BetaPolicyTemplatesEndpoint = "$($script:GraphBeta)/directory/tenantGovernance/governancePolicyTemplates"
$script:BetaRequestsEndpoint = "$($script:GraphBeta)/directory/tenantGovernance/governanceRequests"

# Anmeldung: Standard-Scope und öffentlicher Client, für den die Einwilligung in den Tenants vorab besteht.
$script:GraphDefaultScope = 'https://graph.microsoft.com/.default'
$script:GraphCliClientId = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
# Zweite Anmeldung: Eine andere Redirect-URI-Zeichenfolge wählt einen neuen MSAL-Client mit leerem Cache.
$script:LoopbackRedirectUri = 'http://localhost'

$script:PimRequiredScopes = @(
    'RoleEligibilitySchedule.Read.Directory'
    'RoleAssignmentSchedule.ReadWrite.Directory'
    'User.Read'
)
$script:MasterRequiredScopes = @(
    'TenantGovernance-Setting.Read.All'
    'TenantGovernance-Invitation.Read.All'
    'TenantGovernance-Relationship.Read.All'
    'TenantGovernance-Request.ReadWrite.All'
    'TenantGovernance-PolicyTemplate.Read.All'
) + $script:PimRequiredScopes
$script:MemberRequiredScopes = @(
    'TenantGovernance-Invitation.ReadWrite.All'
    'TenantGovernance-Request.ReadWrite.All'
) + $script:PimRequiredScopes
# Optionaler Scope des Members: Nur das Beenden einer Beziehung (PATCH status = terminated) braucht ihn. Fehlt er, schlägt
# die Anmeldung nicht fehl; erst ein bestätigtes Beenden stoppt mit einer Meldung (Voraussetzung nicht erfüllt).
$script:TerminationScope = 'TenantGovernance-Relationship.ReadWrite.All'
$script:MemberOptionalScopes = @($script:TerminationScope)

# Tenant-Gruppen der Konfiguration (governanceRelationships.json) und ihr Namenspräfix der Templates
# (<Präfix>-Tier<n>-<nn>). Entscheidung Lennart (20. und 23.11.): Bnk, Atr und Rss. Ein Member gehört
# genau einer Gruppe an; Atruvia stellt das sicher. Das Systemtemplate 'default' wird nie verwaltet.
$script:TenantGroupPrefixes = [ordered]@{
    tenantGroupBank     = 'Bnk'
    tenantGroupInhouse  = 'Atr'
    tenantGroupResource = 'Rss'
}
$script:DefaultTemplateId = 'default'

$script:PrimaryGovernanceRoleName = 'Tenant Governance Administrator'
$script:FallbackGovernanceRoleName = 'Global Administrator'
# Feste Reihenfolge der Rollen. Die Rollen-IDs werden zur Laufzeit über den Anzeigenamen ermittelt (keine festen IDs).
$script:GovernanceRoleNames = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
# Beenden einer Beziehung: Das braucht im Member die Rolle 'Tenant Governance Relationship Administrator', ersatzweise
# 'Global Administrator'. 'Tenant Governance Administrator' genügt nicht (Entscheidung Lennart: keine Alternative).
$script:TerminationRoleName = 'Tenant Governance Relationship Administrator'
$script:TerminationRoleNames = @($script:TerminationRoleName, $script:FallbackGovernanceRoleName)
# Alle Rollen, deren ID die Master-Sitzung für die Delegation merkt.
$script:KnownRoleNames = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName, $script:TerminationRoleName)
# Nur Beziehungen mit diesem createdType (vom Administrator genehmigt) kommen zum Beenden in Frage.
$script:TerminationCreatedType = 'approvedByAdmin'
$script:DefaultActivationJustification = 'Automatisierter Governance-Handshake (Invoke-GovernanceHandshake.ps1)'
# Tokens werden nicht erneuert: Je Tenant müssen mindestens so viele Minuten Token- und Rollenlaufzeit bleiben.
$script:MinimumRemainingMinutes = 15
# PIM erlaubt das Deaktivieren einer Rolle frühestens so viele Minuten nach dem Beginn der Aktivierung.
$script:PimMinimumActivationAgeMinutes = 5
# Lehnt der Tenant selfActivate ohne eigene Dauer mit HTTP 400 ab und nennt dabei die Dauer, verlangt er eine Dauer.
$script:DurationRefusalPattern = '(?i)ExpirationRule|scheduleInfo|\bexpiration\b|\bduration\b|\bDauer\b'
# Ein Konto ohne Benutzerobjekt im Tenant (delegierter Administrator aus dem Master) scheitert bei /me und bei den
# PIM-Abfragen mit HTTP 400 und diesem Text.
$script:NoUserObjectPattern = '(?i)Current authenticated context is not valid|requires a signed-in user'
# Phase 2 legt Requests an und nimmt sie an: Vor dem ersten Schreibzugriff müssen beide Sitzungen noch so lange gelten,
# damit kein Request ohne Annahme zurückbleibt.
$script:Phase2MinimumMinutes = 5

# Engine und Lauf.
$script:EngineRequiredFiles = @(
    'AzureApiEngine.psd1'
    'AzureApiEngine.dll'
    'Microsoft.Identity.Client.dll'
    'Microsoft.IdentityModel.Abstractions.dll'
)
$script:EngineRequiredCommands = @(
    'New-AzureApiEngine'
    'Start-AzureApiEngine'
    'Stop-AzureApiEngine'
    'Remove-AzureApiEngine'
    'Connect-AzureApiEngine'
    'Invoke-AzureApiRequest'
    'Resolve-AzureTenantId'
)
$script:MaximumMembersPerRun = 20

# Graph-Transport: sieben Versuche, Wartezeit 4, 8, 16, danach 30 Sekunden.
$script:GraphMaximumAttempts = 7
$script:GraphMaximumDelaySeconds = 30
$script:GraphRequestTimeoutSeconds = 60

$script:GuidPattern = '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
# IDs von Templates und Requests stehen im Pfad oder in einer URL: nur Buchstaben, Ziffern, Bindestrich und Unterstrich.
$script:SafeIdPattern = '^[0-9A-Za-z_-]{1,64}$'
$script:LogFilePath = $null

# Konsolenausgabe: reine Darstellung. Die Logdatei bleibt Klartext (keine Farb- und keine Rahmenzeichen, dieselben Zeilen
# wie bisher plus die neuen). ConsoleIndent ist die Einrückung des laufenden Abschnitts (Master 0, Member 1; je Template
# gibt die Zeile 2 an). DiagnosticOutput (-Diagnostic) zeigt auch die Detailzeilen auf der Konsole. BetaNoticeShown: Der
# Hinweis auf den Rückfall auf beta erscheint auf der Konsole einmal je Lauf. SignInTotals zählt die Anmeldungen des Laufs
# für die Zusammenfassung. Invoke-HandshakeBatch setzt ConsoleIndent, BetaNoticeShown und SignInTotals zu Beginn zurück.
$script:ConsoleIndent = 0
$script:DiagnosticOutput = $false
$script:BetaNoticeShown = $false
$script:SignInTotals = @{ Master = 0; Member = 0 }
# Abgelehnte Beziehungen je Member (FQDN -> Bezeichnungen) für die Zusammenfassung ("nicht beendet") und die Phasen, die
# im Lauf tatsächlich gelaufen sind (Abgleich, Requests, Annahme, Beenden) für die Schlusszeile. Invoke-HandshakeBatch
# setzt beides zu Beginn jedes Laufs zurück.
$script:DeclinedTerminations = @{}
$script:PhasesRun = [System.Collections.Generic.List[string]]::new()
# Banner der Schritte, die die Schlusszeile nennt, in dieser Reihenfolge (Bannertitel -> Name in der Schlusszeile).
$script:SummaryPhaseNames = [ordered]@{
    ABGLEICH = 'Abgleich'
    REQUESTS = 'Requests'
    ANNAHME  = 'Annahme'
    BEENDEN  = 'Beenden'
}
# Breite der Banner und Rahmen in Zeichen.
$script:ConsoleWidth = 60
# Hosts, die Unicode-Zeichen (Symbole, Rahmen) darstellen; jeder andere Host bekommt den ASCII-Rückfall.
$script:ConsoleUnicodeHosts = @('ConsoleHost', 'Visual Studio Code Host')
# Trennpunkt in Titeln und Zählern (Latin-1, in jeder deutschen Codepage vorhanden).
$script:ConsoleDot = [string] [char] 0x00B7
# Symbole je Status: Unicode, ASCII-Rückfall, Level der Logdatei und Farbe. Die Zeichen stehen als Codepunkte im Skript,
# damit die Datei bei jeder Kodierung des Editors unverändert bleibt. Done, Info, Action und Wait gehören zum Level INFO,
# Warning zu WARN und Failed zu ERROR.
$script:StatusSymbols = [ordered]@{
    Done    = [pscustomobject]@{ Unicode = [string] [char] 0x2714; Ascii = '[OK]'; Level = 'INFO'; Color = 'Green' }
    Failed  = [pscustomobject]@{ Unicode = [string] [char] 0x2716; Ascii = '[FEHLER]'; Level = 'ERROR'; Color = 'Red' }
    Warning = [pscustomobject]@{ Unicode = [string] [char] 0x25B2; Ascii = '[WARN]'; Level = 'WARN'; Color = 'Yellow' }
    Info    = [pscustomobject]@{ Unicode = [string] [char] 0x25CF; Ascii = '[INFO]'; Level = 'INFO'; Color = 'Cyan' }
    Action  = [pscustomobject]@{ Unicode = [string] [char] 0x2192; Ascii = '[>]'; Level = 'INFO'; Color = 'Cyan' }
    Wait    = [pscustomobject]@{ Unicode = '?'; Ascii = '[?]'; Level = 'INFO'; Color = 'Magenta' }
}
# Zeichen für Banner und Rahmen, mit ASCII-Rückfall.
$script:ConsoleGlyphs = @{
    Unicode = @{
        BannerStart = [string] [char] 0x2554
        BannerLine  = [string] [char] 0x2550
        BoxTop      = [string] [char] 0x250C
        BoxBottom   = [string] [char] 0x2514
        BoxLine     = [string] [char] 0x2500
        BoxSide     = [string] [char] 0x2502
        Rule        = [string] [char] 0x2500
    }
    Ascii   = @{
        BannerStart = '+'
        BannerLine  = '='
        BoxTop      = '+'
        BoxBottom   = '+'
        BoxLine     = '-'
        BoxSide     = '|'
        Rule        = '-'
    }
}

# Aktive Governance-Sitzung; nur Use-GovernanceSession setzt und stellt sie wieder her.
$script:ActiveSession = $null

# IDs der Governance-Rollen (Anzeigename -> ID), gemerkt aus den Abfragen der Master-Sitzung (PIM-Zuweisungen,
# Beziehungen, Templates). Ein Konto aus dem Master hat im Member kein Benutzerobjekt und keine PIM-Abfrage; seine Rolle
# erkennt das Skript im Claim wids an diesen IDs. Fest hinterlegte IDs gibt es nicht. Invoke-HandshakeBatch leert die
# Tabelle zu Beginn jedes Laufs.
$script:GovernanceRoleIds = @{}

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

function Protect-SensitiveText {
    <#
    .SYNOPSIS
        Entfernt Bearer- und JWT-Werte aus Meldungen.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    $text = [string] $Value
    $text = [regex]::Replace($text, '(?i)\bBearer\s+[A-Za-z0-9._~+/=\-]+', 'Bearer <redacted>')
    $text = [regex]::Replace($text, '\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+', '<redacted-jwt>')

    return $text
}

function Initialize-LogFile {
    <#
    .SYNOPSIS
        Übernimmt -LogPath als Logdatei (Verzeichnis muss existieren); ohne Angabe nur Konsolenausgabe.
    #>
    param(
        [string] $RequestedPath
    )

    if ([string]::IsNullOrWhiteSpace($RequestedPath)) {
        return
    }

    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
        $RequestedPath
    )

    $directory = [System.IO.Path]::GetDirectoryName($fullPath)

    if (-not [System.IO.Directory]::Exists($directory)) {
        throw "Das Verzeichnis für die Logdatei existiert nicht: $directory"
    }

    $script:LogFilePath = $fullPath
}

function Write-Log {
    <#
    .SYNOPSIS
        Schreibt eine Meldung auf die Konsole (mit Symbol, Einrückung und Farbe) und, falls -LogPath gesetzt ist, als
        Klartext mit UTC-Zeitstempel in die Logdatei.
    .DESCRIPTION
        Die einzige Ausgabefunktion des Skripts für normale Meldungen; nur sie ruft Write-Host auf. Bearer- und
        JWT-Werte werden vor jeder Ausgabe entfernt (Protect-SensitiveText); Tokens gelangen weder auf die Konsole noch in
        die Logdatei. Die Logdatei bekommt immer dieselbe Zeile "[Zeitstempel] [Level] Meldung" in UTF-8, auch unter
        -WhatIf, ohne Farb- und Rahmenzeichen und ohne Symbol. Ein Schreibfehler wird gemeldet und bricht den Ablauf nicht
        ab. Die Konsole zeigt die Meldung mit Symbol und Einrückung: WARN mit dem Symbol ▲ in Gelb, ERROR mit ✖ in Rot (ohne
        selbst einen Fehler auszulösen), INFO ohne Symbol oder mit dem gewählten. Die Darstellung hängt von
        Get-ConsoleStyle ab: Bei umgeleiteter Ausgabe, mit NO_COLOR und auf einem Host, der die Zeichen nicht darstellt,
        steht statt des Symbols ein ASCII-Kürzel ([OK] [FEHLER] [WARN] [INFO] [>] [?]), und es gibt keine Farben.
    .PARAMETER Level
        INFO, WARN oder ERROR in der Logdatei. Ohne Angabe gilt das Level des Symbols, sonst INFO.
    .PARAMETER Symbol
        Done (✔), Failed (✖), Warning (▲), Info (●), Action (→) oder Wait (?): das Symbol der Konsolenzeile. Ohne Angabe
        zeigt WARN das Symbol ▲, ERROR das Symbol ✖ und INFO keines.
    .PARAMETER Indent
        Einrückung der Konsolenzeile (0 bis 4 Stufen zu je 2 Zeichen); ohne Angabe die des laufenden Abschnitts.
    .PARAMETER Counter
        Zähler vor dem Text der Konsolenzeile, etwa "Template 1 von 3". Er steht nur auf der Konsole.
    .PARAMETER Highlight
        Hebt die Konsolenzeile hervor (schwarz auf gelb), etwa vor einer Anmeldung im Browser.
    .PARAMETER Detail
        Detailzeile: Sie steht immer in der Logdatei, auf der Konsole nur mit -Diagnostic (gedämpft).
    .PARAMETER ConsoleLine
        Fertig gebaute Konsolenzeile (Teilstücke von New-ConsoleSegment), etwa ein Banner, ein Rahmen oder eine
        Tabellenzeile. Sie ersetzt die Darstellung der Meldung auf der Konsole; die Logdatei bekommt weiter die Meldung.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Message,

        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string] $Level = 'INFO',

        [ValidateSet('Done', 'Failed', 'Warning', 'Info', 'Action', 'Wait')]
        [string] $Symbol,

        [ValidateRange(0, 4)]
        [int] $Indent,

        [string] $Counter = '',

        [switch] $Highlight,

        [switch] $Detail,

        [object[]] $ConsoleLine
    )

    if (-not $PSBoundParameters.ContainsKey('Level') -and $PSBoundParameters.ContainsKey('Symbol')) {
        $Level = [string] $script:StatusSymbols[$Symbol].Level
    }

    $safeMessage = Protect-SensitiveText -Value $Message
    $timestamp = [DateTime]::UtcNow.ToString('o')
    $line = "[$timestamp] [$Level] $safeMessage"

    if (-not $Detail -or $script:DiagnosticOutput) {
        $style = Get-ConsoleStyle

        if ($PSBoundParameters.ContainsKey('ConsoleLine')) {
            $segments = @($ConsoleLine)
        }
        else {
            $symbolName = if ($PSBoundParameters.ContainsKey('Symbol')) {
                $Symbol
            }
            elseif ($Level -eq 'ERROR') {
                'Failed'
            }
            elseif ($Level -eq 'WARN') {
                'Warning'
            }
            else {
                ''
            }
            $lineIndent = if ($PSBoundParameters.ContainsKey('Indent')) { $Indent } else { $script:ConsoleIndent }
            $lineParameters = @{
                Text    = $safeMessage
                Style   = $style
                Symbol  = $symbolName
                Level   = $Level
                Indent  = $lineIndent
                Counter = $Counter
            }
            $segments = @(Get-ConsoleLine @lineParameters -Highlight:$Highlight -Dim:$Detail)
        }

        $last = $segments.Count - 1

        for ($position = 0; $position -le $last; $position++) {
            $segment = $segments[$position]
            $hostParameters = @{
                Object    = (Protect-SensitiveText -Value $segment.Text)
                NoNewline = ($position -lt $last)
            }

            # Farben nur, wenn die Konsole sie zeigen soll (nicht bei umgeleiteter Ausgabe und nicht mit NO_COLOR).
            if ($style.Color) {
                if ($segment.Color) {
                    $hostParameters.ForegroundColor = [string] $segment.Color
                }

                if ($segment.Background) {
                    $hostParameters.BackgroundColor = [string] $segment.Background
                }
            }

            Write-Host @hostParameters
        }
    }

    if (-not $script:LogFilePath) {
        return
    }

    try {
        Add-Content -LiteralPath $script:LogFilePath -Value $line -Encoding UTF8 -WhatIf:$false
    }
    catch {
        Write-Warning "Die Logdatei konnte nicht geschrieben werden: $($_.Exception.Message)"
    }
}

function New-ConsoleSegment {
    <#
    .SYNOPSIS
        Erzeugt ein Teilstück einer Konsolenzeile: Text mit optionaler Vorder- und Hintergrundfarbe.
    #>
    param(
        [AllowEmptyString()]
        [string] $Text = '',

        [string] $Color = '',

        [string] $Background = ''
    )

    return [pscustomobject]@{ Text = $Text; Color = $Color; Background = $Background }
}

function Get-ConsoleStyle {
    <#
    .SYNOPSIS
        Bestimmt, ob die Konsole Farben und Unicode-Zeichen (Symbole, Rahmen) zeigen soll.
    .DESCRIPTION
        Rein rechnerisch. Alle Eingaben haben die Werte der laufenden Sitzung als Vorgabe und bestehen nur, damit sich die
        Entscheidung ohne eigenen Prozess prüfen lässt. Color ist $false,
          - wenn die Ausgabe der Konsole umgeleitet ist (nur bei ConsoleHost; ein Editor-Host leitet seine Ausgabe selbst),
          - wenn die Umgebungsvariable NO_COLOR gesetzt und nicht leer ist (no-color.org) oder
          - wenn TERM den Wert dumb hat.
        Unicode ist nur $true, wenn Color $true ist und der Host die Zeichen darstellt (ConsoleHost und Visual Studio
        Code Host; unter Linux und macOS schreibt die Konsole mit ihrer Ausgabekodierung, die dann alle Zeichen abbilden
        muss). Sonst gilt der ASCII-Rückfall: [OK] [FEHLER] [WARN] [INFO] [>] [?] und Rahmen aus + - | =.
    .OUTPUTS
        PSCustomObject mit Color, Unicode und Reason (der Grund, wenn Unicode $false ist; sonst leer).
    #>
    param(
        [bool] $OutputRedirected,

        [AllowEmptyString()]
        [string] $NoColor,

        [AllowEmptyString()]
        [string] $Term,

        [AllowEmptyString()]
        [string] $HostName,

        [bool] $WindowsHost,

        [AllowNull()]
        [System.Text.Encoding] $Encoding
    )

    if (-not $PSBoundParameters.ContainsKey('OutputRedirected')) {
        try { $OutputRedirected = [Console]::IsOutputRedirected } catch { $OutputRedirected = $true }
    }

    if (-not $PSBoundParameters.ContainsKey('NoColor')) {
        $NoColor = [string] $env:NO_COLOR
    }

    if (-not $PSBoundParameters.ContainsKey('Term')) {
        $Term = [string] $env:TERM
    }

    if (-not $PSBoundParameters.ContainsKey('HostName')) {
        $HostName = [string] $Host.Name
    }

    if (-not $PSBoundParameters.ContainsKey('WindowsHost')) {
        $WindowsHost = [bool] $IsWindows
    }

    if (-not $PSBoundParameters.ContainsKey('Encoding')) {
        try { $Encoding = [Console]::OutputEncoding } catch { $Encoding = $null }
    }

    $reason = ''
    $color = $true

    if (-not [string]::IsNullOrEmpty($NoColor)) {
        $color = $false
        $reason = 'NO_COLOR ist gesetzt'
    }
    elseif ($HostName -eq 'ConsoleHost' -and $OutputRedirected) {
        $color = $false
        $reason = 'die Ausgabe ist umgeleitet'
    }
    elseif ($Term -eq 'dumb') {
        $color = $false
        $reason = 'TERM ist dumb'
    }

    $unicode = $false

    if ($color) {
        $probe = (@($script:StatusSymbols.Values | ForEach-Object { $_.Unicode }) + @($script:ConsoleGlyphs.Unicode.Values)) -join ''

        if ($script:ConsoleUnicodeHosts -notcontains $HostName) {
            $reason = "der Host '$HostName' stellt die Zeichen nicht sicher dar"
        }
        elseif (-not $WindowsHost -and $null -ne $Encoding -and $Encoding.GetString($Encoding.GetBytes($probe)) -ne $probe) {
            $reason = 'die Ausgabekodierung bildet die Zeichen nicht ab'
        }
        else {
            $unicode = $true
        }
    }

    return [pscustomobject]@{ Color = $color; Unicode = $unicode; Reason = $reason }
}

function Get-ConsoleLine {
    <#
    .SYNOPSIS
        Baut die Konsolenzeile zu einer Meldung aus Teilstücken: Einrückung, Symbol, Zähler und Text, mit Farben.
    .DESCRIPTION
        Rein rechnerisch. Die Einrückung ist 2 Zeichen plus 2 je Stufe. Die Spalte des Symbols ist im Unicode-Modus 1 Zeichen
        breit, im ASCII-Modus 8 (die Länge von [FEHLER]), damit der Text in beiden Modi untereinander steht. WARN und
        ERROR färben auch den Text (gelb, rot), jedes andere Level nur das Symbol. Aufruf immer mit @(...).
    .PARAMETER Style
        Das Ergebnis von Get-ConsoleStyle.
    .PARAMETER Symbol
        Der Name eines Eintrags von $script:StatusSymbols oder leer.
    .PARAMETER Highlight
        Schwarz auf gelb.
    .PARAMETER Dim
        Gedämpft (dunkelgrau), für Detailzeilen im Modus -Diagnostic.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Text,

        [Parameter(Mandatory)]
        [object] $Style,

        [string] $Symbol = '',

        [string] $Level = 'INFO',

        [int] $Indent = 0,

        [string] $Counter = '',

        [switch] $Highlight,

        [switch] $Dim
    )

    $symbolText = ''
    $symbolColor = ''

    if ($Symbol) {
        $entry = $script:StatusSymbols[$Symbol]
        $symbolText = if ($Style.Unicode) { [string] $entry.Unicode } else { [string] $entry.Ascii }
        $symbolColor = [string] $entry.Color
    }

    $cellWidth = if ($Style.Unicode) { 1 } else { 8 }
    $textColor = switch ($Level) {
        'ERROR' { 'Red' }
        'WARN' { 'Yellow' }
        default { '' }
    }
    $cellColor = $symbolColor
    $counterColor = 'Cyan'
    $background = ''

    if ($Highlight) {
        $cellColor = 'Black'
        $textColor = 'Black'
        $counterColor = 'Black'
        $background = 'Yellow'
    }
    elseif ($Dim) {
        $cellColor = 'DarkGray'
        $textColor = 'DarkGray'
        $counterColor = 'DarkGray'
    }

    $segments = [System.Collections.Generic.List[object]]::new()
    $segments.Add((New-ConsoleSegment -Text (' ' * (2 + 2 * $Indent))))
    $segments.Add((New-ConsoleSegment -Text $symbolText.PadRight($cellWidth) -Color $cellColor -Background $background))
    $segments.Add((New-ConsoleSegment -Text ' ' -Background $background))

    if ($Counter) {
        $segments.Add((New-ConsoleSegment -Text "$Counter $($script:ConsoleDot) " -Color $counterColor -Background $background))
    }

    $segments.Add((New-ConsoleSegment -Text $Text -Color $textColor -Background $background))

    return $segments.ToArray()
}

function Get-BannerLine {
    <#
    .SYNOPSIS
        Baut die Zeile eines Banners: "╔══ TITEL ═══" (ASCII: "+== TITEL ===") bis zur festen Breite.
    .DESCRIPTION
        Rein rechnerisch. Ein Schritt (-Step) innerhalb eines Members ist leichter: "╔═ TITEL ═══", dunkler und mit der
        Einrückung des Abschnitts. Die Logdatei bekommt dazu die Klartextzeile "=== TITEL ===" (Schritt: "--- TITEL ---").
    .OUTPUTS
        PSCustomObject mit Plain (Zeile der Logdatei) und Segment (Konsolenzeile).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Title,

        [Parameter(Mandatory)]
        [object] $Style,

        [int] $Padding = 0,

        [switch] $Step,

        [switch] $BlankBefore
    )

    $glyphs = if ($Style.Unicode) { $script:ConsoleGlyphs.Unicode } else { $script:ConsoleGlyphs.Ascii }
    $lead = if ($Step) { $glyphs.BannerStart + $glyphs.BannerLine } else { $glyphs.BannerStart + $glyphs.BannerLine + $glyphs.BannerLine }
    $head = (' ' * $Padding) + $lead + ' ' + $Title + ' '
    $text = $head + ($glyphs.BannerLine * [Math]::Max(3, $script:ConsoleWidth - $head.Length))
    $marker = if ($Step) { '---' } else { '===' }
    $color = if ($Step) { 'DarkCyan' } else { 'Cyan' }
    $segments = [System.Collections.Generic.List[object]]::new()

    if ($BlankBefore) {
        $segments.Add((New-ConsoleSegment -Text ([Environment]::NewLine)))
    }

    $segments.Add((New-ConsoleSegment -Text $text -Color $color))

    return [pscustomobject]@{ Plain = "$marker $Title $marker"; Segment = $segments.ToArray() }
}

function Write-Phase {
    <#
    .SYNOPSIS
        Gibt das Banner einer Phase aus: eine Zeile "╔══ TITEL ═══" auf der Konsole, "=== TITEL ===" in der Logdatei.
    .DESCRIPTION
        Die Phasen des Laufs: VORBEREITUNG, PHASE 1 · MASTER, PHASE 2 · TEMPLATES, MEMBER n von N, dann je Member ABGLEICH,
        REQUESTS, ANNAHME, PRÜFUNG und BEENDEN, zuletzt ZUSAMMENFASSUNG. Ein Banner der Art Phase oder Member steht in
        Spalte 0, mit einer Leerzeile davor; danach gilt die Einrückung 0 (Phase) oder 1 (Member) für die folgenden
        Meldungen (Master 0, Member 1, je Template 2). Ein Schritt (Step) steht mit der Einrückung des Abschnitts und
        ändert sie nicht. Das Banner läuft über Write-Log. Die Schritte ABGLEICH, REQUESTS, ANNAHME und BEENDEN merkt die
        Funktion je Lauf in $script:PhasesRun für die Schlusszeile ("Phasen abgeschlossen: ...").
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Title,

        [ValidateSet('Phase', 'Member', 'Step')]
        [string] $Kind = 'Phase'
    )

    $style = Get-ConsoleStyle
    $isStep = ($Kind -eq 'Step')
    $padding = if ($isStep) { 2 + 2 * $script:ConsoleIndent } else { 0 }
    $banner = Get-BannerLine -Title $Title -Style $style -Padding $padding -Step:$isStep -BlankBefore:(-not $isStep)

    Write-Log -Message $banner.Plain -ConsoleLine $banner.Segment

    $phaseName = $script:SummaryPhaseNames[$Title]

    if ($phaseName -and -not $script:PhasesRun.Contains($phaseName)) {
        $script:PhasesRun.Add($phaseName)
    }

    if ($Kind -eq 'Member') {
        $script:ConsoleIndent = 1
    }
    elseif ($Kind -eq 'Phase') {
        $script:ConsoleIndent = 0
    }
}

function Write-SignInNotice {
    <#
    .SYNOPSIS
        Gibt vor jeder interaktiven Anmeldung eine hervorgehobene Zeile aus: Tenant, Kontoart und der Hinweis aufs Fenster.
    .DESCRIPTION
        Die Zeile nennt den Tenant, die Art des Kontos, das der Operator im Browser wählen soll, und dass das
        Anmeldefenster hinter anderen Fenstern liegen kann. Das Skript übergibt keine Kontovorgabe (kein Login-Hint); die
        Zeile ist nur ein Hinweis.
          Master          das Konto des Master-Tenants
          Member          ein Konto des Members oder ein Master-Konto (Delegation, GDAP)
          zweite Anmeldung dasselbe Konto wie bei der ersten Anmeldung, mit dem Grund (-Reason)
    .PARAMETER Second
        Zweite Anmeldung (neuer MSAL-Client): dasselbe Konto wie zuvor.
    .PARAMETER Reason
        Nur bei -Second: warum eine zweite Anmeldung nötig ist.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [switch] $Second,

        [string] $Reason = ''
    )

    $kind = [string] $Session.Kind
    $fqdn = [string] $Session.TenantFqdn
    $window = 'Das Anmeldefenster kann hinter anderen Fenstern liegen.'

    if ($Second) {
        $reasonText = if ($Reason) { "$Reason " } else { '' }
        $text = "Zweite Anmeldung am $kind ${fqdn}: ${reasonText}Bitte dasselbe Konto wie zuvor wählen ('$($Session.Account)'). $window"
    }
    elseif ($kind -eq 'Master') {
        $text = "Anmeldung am Master ${fqdn}: Bitte das Konto des Master-Tenants wählen. $window"
    }
    else {
        $text = "Anmeldung am Member ${fqdn}: Bitte ein Konto des Members oder ein Master-Konto (Delegation, GDAP) wählen. $window"
    }

    Write-Log -Message $text -Symbol Wait -Highlight
}

function Get-ConsoleBox {
    <#
    .SYNOPSIS
        Baut einen Rahmen für die Konsole: "┌─ TITEL ──" (ASCII: "+- TITEL --"), je Zeile "│ Label  Text" und die untere Linie.
    .DESCRIPTION
        Rein rechnerisch. Die Zeilen des Rahmens stehen in einem Konsolenstück, getrennt durch Zeilenumbrüche, damit eine
        Ausgabe genügt. Der Rahmen ist nur für die Konsole; die Logdatei bekommt die Klartextzeilen des Aufrufers.
    .PARAMETER Row
        Je Zeile Label, Text und optional Color (Farbe des Textes).
    .PARAMETER Padding
        Anzahl der Leerzeichen vor dem Rahmen.
    .OUTPUTS
        PSCustomObject mit Segment (die Konsolenzeile aus allen Zeilen des Rahmens).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Title,

        [Parameter(Mandatory)]
        [object[]] $Row,

        [Parameter(Mandatory)]
        [object] $Style,

        [int] $Padding = 0
    )

    $glyphs = if ($Style.Unicode) { $script:ConsoleGlyphs.Unicode } else { $script:ConsoleGlyphs.Ascii }
    $space = ' ' * $Padding
    $labelWidth = [int] (@($Row | ForEach-Object { ([string] $_.Label).Length }) | Measure-Object -Maximum).Maximum
    $newLine = [Environment]::NewLine
    $segments = [System.Collections.Generic.List[object]]::new()

    $top = $space + $glyphs.BoxTop + $glyphs.BoxLine + ' ' + $Title + ' '
    $segments.Add((New-ConsoleSegment -Text ($top + ($glyphs.BoxLine * [Math]::Max(3, $script:ConsoleWidth - $top.Length))) -Color 'DarkGray'))

    foreach ($entry in $Row) {
        $segments.Add((New-ConsoleSegment -Text $newLine))
        $segments.Add((New-ConsoleSegment -Text ($space + $glyphs.BoxSide + ' ') -Color 'DarkGray'))
        $segments.Add((New-ConsoleSegment -Text (([string] $entry.Label).PadRight($labelWidth) + ' ') -Color 'DarkGray'))
        $segments.Add((New-ConsoleSegment -Text ([string] $entry.Text) -Color ([string] $entry.Color)))
    }

    $segments.Add((New-ConsoleSegment -Text $newLine))
    $segments.Add((New-ConsoleSegment -Text ($space + $glyphs.BoxBottom + ($glyphs.BoxLine * [Math]::Max(3, $script:ConsoleWidth - $Padding - 1))) -Color 'DarkGray'))

    return [pscustomobject]@{ Segment = $segments.ToArray() }
}

function Get-SummaryTable {
    <#
    .SYNOPSIS
        Baut die Tabelle der Zusammenfassung: je Member eine Zeile mit Status, Created, Renewed, Current, Orphans,
        Terminated, TerminationSkipped, Abgelehnt (TerminationDeclined) und Dauer.
    .DESCRIPTION
        Rein rechnerisch. Kopfzeile, Trennlinie und je Member eine Zeile. Die Konsole färbt den Status (Ready und Invited
        grün, Planned gelb, Failed rot) und die Zählwerte (0 gedämpft; Created, Renewed und Terminated grün, Orphans,
        TerminationSkipped und Abgelehnt gelb, sobald sie größer als 0 sind); die Logdatei bekommt dieselben Zeilen als
        Klartext. Die Werte stammen aus den Ergebnisobjekten, die unverändert bleiben (Dauer ist deren Duration).
    .OUTPUTS
        Je Zeile ein PSCustomObject mit Plain (Zeile der Logdatei) und Segment (Konsolenzeile). Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Result,

        [Parameter(Mandatory)]
        [object] $Style
    )

    $glyphs = if ($Style.Unicode) { $script:ConsoleGlyphs.Unicode } else { $script:ConsoleGlyphs.Ascii }
    $memberWidth = [Math]::Max(6, [int] (@($Result | ForEach-Object { ([string] $_.Member).Length }) | Measure-Object -Maximum).Maximum)
    $columns = @(
        [pscustomobject]@{ Name = 'Member'; Header = 'Member'; Width = $memberWidth; Right = $false }
        [pscustomobject]@{ Name = 'Status'; Header = 'Status'; Width = 7; Right = $false }
        [pscustomobject]@{ Name = 'Created'; Header = 'Created'; Width = 7; Right = $true }
        [pscustomobject]@{ Name = 'Renewed'; Header = 'Renewed'; Width = 7; Right = $true }
        [pscustomobject]@{ Name = 'Current'; Header = 'Current'; Width = 7; Right = $true }
        [pscustomobject]@{ Name = 'Orphans'; Header = 'Orphans'; Width = 7; Right = $true }
        [pscustomobject]@{ Name = 'Terminated'; Header = 'Terminated'; Width = 10; Right = $true }
        [pscustomobject]@{ Name = 'TerminationSkipped'; Header = 'TerminationSkipped'; Width = 18; Right = $true }
        [pscustomobject]@{ Name = 'TerminationDeclined'; Header = 'Abgelehnt'; Width = 9; Right = $true }
        [pscustomobject]@{ Name = 'Duration'; Header = 'Dauer'; Width = 8; Right = $false }
    )
    $statusColors = @{ Ready = 'Green'; Invited = 'Green'; Planned = 'Yellow'; Failed = 'Red' }
    $positiveColors = @{
        Created = 'Green'; Renewed = 'Green'; Terminated = 'Green'
        Orphans = 'Yellow'; TerminationSkipped = 'Yellow'; TerminationDeclined = 'Yellow'
    }
    $lines = [System.Collections.Generic.List[object]]::new()

    $addLine = {
        param([string[]] $Cell, [string[]] $CellColor, [string[]] $PlainCell)

        $segments = [System.Collections.Generic.List[object]]::new()
        $segments.Add((New-ConsoleSegment -Text '  '))

        for ($index = 0; $index -lt $columns.Count; $index++) {
            if ($index -gt 0) {
                $segments.Add((New-ConsoleSegment -Text ' '))
            }

            $text = if ($columns[$index].Right) { $Cell[$index].PadLeft($columns[$index].Width) } else { $Cell[$index].PadRight($columns[$index].Width) }
            $segments.Add((New-ConsoleSegment -Text $text -Color $CellColor[$index]))
        }

        # Die Logdatei bekommt Klartext in ASCII; nur die Konsole zeigt die Trennlinie mit dem Rahmenzeichen.
        $plain = (@(for ($index = 0; $index -lt $columns.Count; $index++) {
                    if ($columns[$index].Right) { $PlainCell[$index].PadLeft($columns[$index].Width) } else { $PlainCell[$index].PadRight($columns[$index].Width) }
                }) -join ' ').TrimEnd()
        $lines.Add([pscustomobject]@{ Plain = $plain; Segment = $segments.ToArray() })
    }

    $headerCells = @($columns | ForEach-Object { $_.Header })
    & $addLine $headerCells @($columns | ForEach-Object { 'Cyan' }) $headerCells
    & $addLine @($columns | ForEach-Object { [string] ($glyphs.Rule * $_.Width) }) @($columns | ForEach-Object { 'DarkGray' }) @($columns | ForEach-Object { [string] ('-' * $_.Width) })

    foreach ($entry in $Result) {
        $cells = [System.Collections.Generic.List[string]]::new()
        $colors = [System.Collections.Generic.List[string]]::new()

        foreach ($column in $columns) {
            $value = [string] (Get-SafeProperty -InputObject $entry -Name $column.Name -Default '')
            $color = ''

            if ($column.Name -eq 'Status') {
                $color = [string] $statusColors[$value]
            }
            elseif ($column.Name -eq 'Duration') {
                $color = 'DarkGray'
            }
            elseif ($column.Right) {
                $color = if ($value -eq '0' -or $value -eq '') { 'DarkGray' } elseif ($positiveColors.ContainsKey($column.Name)) { $positiveColors[$column.Name] } else { '' }
            }

            $cells.Add($value)
            $colors.Add($color)
        }

        & $addLine $cells.ToArray() $colors.ToArray() $cells.ToArray()
    }

    return $lines.ToArray()
}

function Write-RunSummary {
    <#
    .SYNOPSIS
        Gibt die Zusammenfassung des Laufs aus: eine Tabelle je Member und die Zeile "Anmeldungen: N (Master a, Member b)".
    .DESCRIPTION
        Die Tabelle (Get-SummaryTable) steht auf der Konsole farbig und in der Logdatei als Klartext. Danach je abgelehnter
        Beziehung eine Zeile "<Member>: nicht beendet (Antwort Nein): <Beziehung>" aus $script:DeclinedTerminations. Die
        Anmeldungen zählt $script:SignInTotals (Connect-GovernanceTenant und Update-GovernanceSessionToken). Die
        Ergebnisobjekte bleiben unverändert; die Funktion liest sie nur.
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Result
    )

    if (@($Result).Count -eq 0) {
        return
    }

    $style = Get-ConsoleStyle

    foreach ($tableLine in @(Get-SummaryTable -Result $Result -Style $style)) {
        Write-Log -Message $tableLine.Plain -ConsoleLine $tableLine.Segment
    }

    foreach ($memberName in @($script:DeclinedTerminations.Keys | Sort-Object)) {
        foreach ($declinedLabel in @($script:DeclinedTerminations[$memberName])) {
            Write-Log -Message "${memberName}: nicht beendet (Antwort Nein): $declinedLabel" -Symbol Info
        }
    }

    $master = [int] $script:SignInTotals.Master
    $member = [int] $script:SignInTotals.Member
    Write-Log -Message "Anmeldungen: $($master + $member) (Master $master, Member $member)" -Symbol Info
}

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------

function Get-SafeProperty {
    <#
    .SYNOPSIS
        Liefert den Wert einer Eigenschaft (Objekt oder Dictionary); fehlt sie, den Standardwert.
    .DESCRIPTION
        Unter StrictMode löst der direkte Zugriff auf eine fehlende Eigenschaft einen Fehler aus; Graph-Antworten
        enthalten nicht in jedem Fall alle Felder. Eine Liste oder Menge als Wert kommt als Rückgabewert der Funktion
        aufgerollt zurück (leer: $null, ein Element: das Element selbst, mehrere: object[]). Für Elemente daher
        @(Get-SafeArray ...) verwenden; eine Liste oder Menge, die weiter benutzt wird (.Add(), .Count), direkt aus der
        Eigenschaft lesen.
    #>
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Default = $null
    )

    if ($null -eq $InputObject) {
        return $Default
    }

    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) {
            return $InputObject[$Name]
        }

        return $Default
    }

    $property = $InputObject.PSObject.Properties[$Name]

    if ($null -eq $property) {
        return $Default
    }

    return $property.Value
}

function Get-SafeArray {
    <#
    .SYNOPSIS
        Liefert die Elemente einer Listen-Eigenschaft ohne $null-Einträge; fehlt sie, nichts.
    .DESCRIPTION
        Aufruf immer mit @(...), damit auch null oder ein Element ein Array ergibt.
    #>
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $value = Get-SafeProperty -InputObject $InputObject -Name $Name

    if ($null -eq $value) {
        return
    }

    foreach ($item in @($value)) {
        if ($null -ne $item) {
            $item
        }
    }
}

function ConvertTo-UtcDateTime {
    <#
    .SYNOPSIS
        Wandelt einen Graph-Zeitstempel (Text, DateTime oder DateTimeOffset) in UTC um; bei Fehlern $null.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return $null
    }

    if ($Value -is [DateTimeOffset]) {
        return $Value.UtcDateTime
    }

    if ($Value -is [DateTime]) {
        if ($Value.Kind -eq [DateTimeKind]::Unspecified) {
            return [DateTime]::SpecifyKind($Value, [DateTimeKind]::Utc)
        }

        return $Value.ToUniversalTime()
    }

    $text = ([string] $Value).Trim()

    if ($text.Length -eq 0) {
        return $null
    }

    $parsed = [DateTimeOffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal
    $culture = [System.Globalization.CultureInfo]::InvariantCulture

    if ([DateTimeOffset]::TryParse($text, $culture, $styles, [ref] $parsed)) {
        return $parsed.UtcDateTime
    }

    return $null
}

function Test-TenantIdentifier {
    <#
    .SYNOPSIS
        Prüft, ob ein Wert eine Tenant-GUID oder ein FQDN ist (Schutz vor Zeichen, die in URLs und Filtern stören).
    #>
    param(
        [AllowNull()]
        [string] $Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $false
    }

    $fqdnPattern = '^(?=.{4,253}$)([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$'

    return ($Value -match $script:GuidPattern) -or ($Value -match $fqdnPattern)
}

function ConvertFrom-UnixTimeSeconds {
    <#
    .SYNOPSIS
        Wandelt einen Unix-Zeitstempel in Sekunden (JWT-Claims iat und exp) in UTC um; bei ungültigen Werten $null.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string] $Value)) {
        return $null
    }

    try {
        return [DateTimeOffset]::FromUnixTimeSeconds([long] $Value).UtcDateTime
    }
    catch {
        return $null
    }
}

function Format-UtcAndLocalTime {
    <#
    .SYNOPSIS
        Formatiert eine UTC-Zeit für Meldungen an den Operator zusammen mit der Ortszeit.
    .DESCRIPTION
        Graph und Token liefern UTC. Ohne Ortszeit werden Gültigkeitsangaben leicht um die Zeitzonendifferenz
        falsch gelesen.
    #>
    param(
        [AllowNull()]
        [object] $Utc
    )

    if ($null -eq $Utc) {
        return 'unbekannt'
    }

    $utcTime = ([DateTime] $Utc).ToUniversalTime()

    return '{0:yyyy-MM-dd HH:mm} UTC ({1:HH:mm} Ortszeit)' -f $utcTime, $utcTime.ToLocalTime()
}

# ---------------------------------------------------------------------------
# Engine
# ---------------------------------------------------------------------------

function Get-EngineMissingMessage {
    <#
    .SYNOPSIS
        Baut die Meldung für ein fehlendes Engine-Modul einschließlich des Hinweises, wo es zu beschaffen ist.
    .DESCRIPTION
        Das Skript baut oder lädt nichts herunter. Das gebaute Modul stellt Lennart bereit. Die Meldung nennt die
        erforderlichen Dateien und den Standardordner neben dem Skript.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Problem
    )

    $defaultFolder = Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'

    return (
        "$Problem Das Skript baut oder lädt nichts herunter. Das gebaute Modul der AzureApiEngine stellt Lennart " +
        'bereit. Der Modulordner muss AzureApiEngine.psd1, AzureApiEngine.dll, Microsoft.Identity.Client.dll und ' +
        'Microsoft.IdentityModel.Abstractions.dll enthalten. ' +
        "Den Ordner nach '$defaultFolder' legen (Standard, neben dem Skript) oder mit -EngineModulePath angeben. " +
        'Heruntergeladene Dateien vorher mit Unblock-File freigeben.'
    )
}

function Import-GovernanceEngine {
    <#
    .SYNOPSIS
        Prüft den gebauten Modulordner der AzureApiEngine und lädt das Modul.
    .DESCRIPTION
        Akzeptiert den Modulordner oder den Pfad der AzureApiEngine.psd1. Fehlt eine der Dateien
        AzureApiEngine.psd1, AzureApiEngine.dll, Microsoft.Identity.Client.dll oder
        Microsoft.IdentityModel.Abstractions.dll, stoppt die Funktion mit einer Meldung, die die fehlende Datei nennt
        und sagt, wo das Modul zu beschaffen ist. Es wird nichts gebaut oder heruntergeladen.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)

    if (-not (Test-Path -LiteralPath $fullPath)) {
        throw (Get-EngineMissingMessage -Problem "Der Pfad '$fullPath' des Engine-Moduls existiert nicht.")
    }

    $moduleDirectory = if (Test-Path -LiteralPath $fullPath -PathType Container) {
        $fullPath
    }
    else {
        Split-Path -Path $fullPath -Parent
    }

    foreach ($fileName in $script:EngineRequiredFiles) {
        $filePath = Join-Path -Path $moduleDirectory -ChildPath $fileName

        if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
            $problem = "Die Datei '$fileName' fehlt im Modulordner '$moduleDirectory'."
            throw (Get-EngineMissingMessage -Problem $problem)
        }
    }

    $manifestPath = Join-Path -Path $moduleDirectory -ChildPath 'AzureApiEngine.psd1'

    try {
        Import-Module -Name $manifestPath -Force -ErrorAction Stop
    }
    catch {
        $detail = Protect-SensitiveText -Value $_.Exception.Message
        throw (
            "Das Engine-Modul konnte aus '$manifestPath' nicht geladen werden: $detail " +
            'Bei heruntergeladenen Dateien zuerst Unblock-File auf den Modulordner anwenden. Die Engine setzt ' +
            'PowerShell 7.6 oder neuer voraus (net10.0).'
        )
    }

    foreach ($commandName in $script:EngineRequiredCommands) {
        if (-not (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
            throw "Das Engine-Modul '$manifestPath' stellt das Cmdlet '$commandName' nicht bereit."
        }
    }
}

function New-GovernanceEngine {
    <#
    .SYNOPSIS
        Erstellt und startet die AzureApiEngine mit genau einem Versuch je Anfrage.
    .DESCRIPTION
        Die eingebauten Profile der Engine wiederholen HTTP 429, 502, 503 und 504 bis zu fünfmal. Das würde sich mit
        den gezielten Wiederholungen in Invoke-Graph vervielfachen. Die Retry-Richtlinie hat deshalb einen Versuch
        und keine Regeln; alle Wiederholungen liegen in Invoke-Graph. Weitere Einstellungen: kein Batching, keine
        Vereinfachung der value-Eigenschaft und kein automatisches Paging, damit Antworten die Form der Graph-Seite
        behalten (value und @odata.nextLink), sowie die vollständige Fehlerzusammenfassung.
    #>
    $retryPolicy = [AzureApiEngine.AzureApiRetryPolicyConfig]::new()
    $retryPolicy.DefaultMaxAttempts = 1
    $retryPolicy.Rules.Clear()

    $engineParameters = @{
        RetryPolicyConfig = $retryPolicy
        DisableBatch      = $true
        ValueFlattening   = 'NoFlatten'
        PagingMode        = 'Manual'
        FullErrorSummary  = $true
        Concurrency       = 2
    }
    $engine = New-AzureApiEngine @engineParameters

    try {
        Start-AzureApiEngine -Engine $engine
    }
    catch {
        Stop-GovernanceEngine -Engine $engine
        throw
    }

    return $engine
}

function Stop-GovernanceEngine {
    <#
    .SYNOPSIS
        Stoppt die Engine und gibt sie frei; Fehler werden gemeldet und überdecken keine Ausnahme im finally-Block.
    #>
    param(
        [AllowNull()]
        [object] $Engine
    )

    if ($null -eq $Engine) {
        return
    }

    try {
        Stop-AzureApiEngine -Engine $Engine -TimeoutSeconds 30
    }
    catch {
        Write-Log -Level WARN -Message (
            "Die AzureApiEngine ließ sich nicht sauber stoppen: $(Protect-SensitiveText -Value $_.Exception.Message)"
        )
    }

    try {
        Remove-AzureApiEngine -Engine $Engine
    }
    catch {
        Write-Log -Level WARN -Message (
            "Die AzureApiEngine ließ sich nicht freigeben: $(Protect-SensitiveText -Value $_.Exception.Message)"
        )
    }
}

function Resolve-GovernanceTenantId {
    <#
    .SYNOPSIS
        Löst FQDN oder GUID eines Tenants über Resolve-AzureTenantId in die Tenant-ID auf; sonst $null.
    .DESCRIPTION
        Kein Graph-Aufruf: Die Engine fragt den öffentlichen Metadatenendpunkt von login.microsoftonline.com ohne
        Anmeldung ab. Das Ergebnis ist die GUID im Format D in Kleinbuchstaben; nur so trifft die spätere Anmeldung
        denselben MSAL-Client wie die Abfrage der Token-Claims.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Tenant
    )

    if (-not (Test-TenantIdentifier -Value $Tenant)) {
        return $null
    }

    try {
        $resolved = [string] (Resolve-AzureTenantId -Tenant $Tenant.Trim() -TimeoutSeconds 20)
    }
    catch {
        Write-Verbose "Die Tenant-ID zu '$Tenant' konnte nicht aufgelöst werden: $($_.Exception.Message)"
        return $null
    }

    if ($resolved -notmatch $script:GuidPattern) {
        return $null
    }

    return ([guid] $resolved).ToString('D')
}

# ---------------------------------------------------------------------------
# Token und Anmeldung
# ---------------------------------------------------------------------------

function ConvertFrom-AccessToken {
    <#
    .SYNOPSIS
        Dekodiert die Claims eines Zugriffstokens im Speicher.
    .DESCRIPTION
        Liest nur das Payload-Segment und liefert die benötigten, nicht geheimen Claims. Der Tokenwert wird weder
        ausgegeben noch gespeichert und kommt in keiner Fehlermeldung vor. Ein Token gilt als delegiert, wenn es
        Scopes (scp) trägt und nicht als Anwendungstoken (idtyp = app) ausgestellt wurde. HomeTenantId ist der Tenant
        des Kontos: die GUID aus dem Claim idp (Identitätsanbieter), ohne idp der Tenant des Tokens (tid). Ein Konto
        aus einem anderen Tenant (Gast oder Master-Konto) trägt idp mit der ID seines Heimat-Tenants; ist
        idp keine Tenant-URL (etwa ein Microsoft-Konto), bleibt HomeTenantId leer.
    .OUTPUTS
        PSCustomObject mit TenantId, HomeTenantId, Account, Scopes, Wids, IdType, IsDelegated, IssuedAt und Expires (UTC).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $AccessToken
    )

    $segments = $AccessToken.Split('.')

    if ($segments.Count -lt 2) {
        throw 'Das Zugriffstoken enthält kein lesbares Payload-Segment.'
    }

    try {
        $payloadText = $segments[1].Replace('-', '+').Replace('_', '/')
        $payloadText = $payloadText.PadRight($payloadText.Length + (4 - $payloadText.Length % 4) % 4, '=')
        $payload = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payloadText)) |
            ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw 'Das Zugriffstoken enthält kein lesbares Payload-Segment.'
    }

    $account = ''

    foreach ($claimName in @('upn', 'unique_name', 'preferred_username', 'email')) {
        $candidate = [string] (Get-SafeProperty -InputObject $payload -Name $claimName)

        if (-not [string]::IsNullOrWhiteSpace($candidate)) {
            $account = $candidate
            break
        }
    }

    $scopes = @(([string] (Get-SafeProperty -InputObject $payload -Name 'scp')) -split ' ' | Where-Object { $_ })
    $idType = [string] (Get-SafeProperty -InputObject $payload -Name 'idtyp')
    $tenantId = [string] (Get-SafeProperty -InputObject $payload -Name 'tid')
    $identityProvider = [string] (Get-SafeProperty -InputObject $payload -Name 'idp')
    $homeTenantId = $tenantId

    if (-not [string]::IsNullOrWhiteSpace($identityProvider)) {
        $homeMatch = [regex]::Match($identityProvider, '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}')
        $homeTenantId = if ($homeMatch.Success) { $homeMatch.Value.ToLowerInvariant() } else { '' }
    }

    return [pscustomobject]@{
        TenantId     = $tenantId
        HomeTenantId = $homeTenantId
        Account      = $account
        Scopes       = [string[]] $scopes
        Wids         = [string[]] @(Get-SafeArray -InputObject $payload -Name 'wids')
        IdType       = $idType
        IsDelegated  = ($scopes.Count -gt 0) -and ($idType -ne 'app')
        IssuedAt     = ConvertFrom-UnixTimeSeconds -Value (Get-SafeProperty -InputObject $payload -Name 'iat')
        Expires      = ConvertFrom-UnixTimeSeconds -Value (Get-SafeProperty -InputObject $payload -Name 'exp')
    }
}

function Request-EngineToken {
    <#
    .SYNOPSIS
        Fragt den MSAL-Client der Engine nach einem Token für einen Tenant; ohne Token $null.
    .DESCRIPTION
        Ohne -NewClient antwortet derselbe MSAL-Client, den Connect-AzureApiEngine angelegt hat (gleicher Tenant,
        gleicher Client, gleiche Redirect-URI), aus seinem Cache ohne Eingabeaufforderung. Dafür muss die
        Redirect-URI ein echtes null sein (NullString): PowerShell macht aus $null für einen .NET-String-Parameter
        sonst eine leere Zeichenfolge, und die Engine bildet den Client-Schlüssel aus der Redirect-URI.
        Mit -NewClient wählt eine andere Redirect-URI-Zeichenfolge einen neuen MSAL-Client mit leerem Cache. Der
        Operator meldet sich dann erneut interaktiv an, und MSAL kann kein vor der Rollenaktivierung ausgestelltes
        Token zurückgeben. Das Token wird hier nicht in die Engine übernommen; das geschieht erst nach der Prüfung
        (Update-GovernanceSessionToken).
    .OUTPUTS
        PSCustomObject mit Entry (das Token der Engine, nur im Speicher) und Claims, oder $null.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $TenantId,

        [switch] $NewClient
    )

    $normalizedTenantId = ([guid] $TenantId).ToString('D')
    $redirectUri = if ($NewClient) {
        $script:LoopbackRedirectUri
    }
    else {
        [System.Management.Automation.Language.NullString]::Value
    }
    $scopes = [string[]] @($script:GraphDefaultScope)

    $entry = $Engine.Msal.AcquireInteractiveAsync(
        $normalizedTenantId,
        $scopes,
        $script:GraphCliClientId,
        $redirectUri,
        [System.Threading.CancellationToken]::None
    ).GetAwaiter().GetResult()

    if ($null -eq $entry -or [string]::IsNullOrWhiteSpace([string] $entry.Token)) {
        return $null
    }

    return [pscustomobject]@{
        Entry  = $entry
        Claims = ConvertFrom-AccessToken -AccessToken ([string] $entry.Token)
    }
}

function Get-EngineTokenClaims {
    <#
    .SYNOPSIS
        Liest die Claims des Tokens, das die Engine für einen Tenant hält; ohne Token $null.
    .DESCRIPTION
        Connect-AzureApiEngine liefert das Token nicht zurück. Die Funktion fragt über Request-EngineToken denselben
        MSAL-Client nach dem Token; er antwortet aus seinem Cache ohne Eingabeaufforderung.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $TenantId
    )

    $result = Request-EngineToken -Engine $Engine -TenantId $TenantId

    if ($null -eq $result) {
        return $null
    }

    return $result.Claims
}

function Assert-TokenIdentity {
    <#
    .SYNOPSIS
        Prüft nach jeder Anmeldung Tenant, Anmeldeart, Konto und Scopes und bricht bei Abweichung ab.
    .DESCRIPTION
        Vor dem ersten Graph-Aufruf müssen alle Bedingungen gelten: Die Tenant-ID des Tokens entspricht der
        aufgelösten Tenant-ID, das Token ist ein delegiertes Token, und alle erforderlichen Scopes stehen im Token.
        Mit -ForbiddenTenantId wird der Master für einen Member ausgeschlossen. Mit -ExpectedAccount muss die
        erneute Anmeldung dasselbe Konto liefern. Fehlt ein Scope, nennt die Meldung Tenant, Konto und Scope; das
        Skript fordert keine Einwilligung an und erteilt keine.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Claims,

        [Parameter(Mandatory)]
        [string] $ExpectedTenantId,

        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [Parameter(Mandatory)]
        [string[]] $RequiredScopes,

        [string] $ForbiddenTenantId = '',

        [string] $ExpectedAccount = ''
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $tokenTenantId = [string] $Claims.TenantId
    $account = [string] $Claims.Account
    $shownTenantId = if ([string]::IsNullOrWhiteSpace($tokenTenantId)) { '(unbekannt)' } else { $tokenTenantId }

    if (-not [string]::IsNullOrWhiteSpace($ForbiddenTenantId) -and
        [string]::Equals($tokenTenantId, $ForbiddenTenantId, $comparison)) {
        throw (
            "Die Anmeldung erfolgte im Master-Tenant $tokenTenantId; erwartet wird der Member-Tenant $TenantFqdn " +
            "($ExpectedTenantId). Bitte erneut anmelden und ein Konto des Member-Tenants wählen."
        )
    }

    if (-not [string]::Equals($tokenTenantId, $ExpectedTenantId, $comparison)) {
        throw (
            "Die Anmeldung erfolgte im Tenant $shownTenantId; erwartet wird $TenantFqdn ($ExpectedTenantId). " +
            'Bitte erneut anmelden und ein Konto dieses Tenants wählen.'
        )
    }

    if (-not [bool] $Claims.IsDelegated) {
        throw (
            "Das Token für den Tenant '$TenantFqdn' ist kein delegiertes Token (Anmeldung im Namen eines " +
            'Benutzers); erwartet wird eine interaktive Benutzeranmeldung.'
        )
    }

    if ([string]::IsNullOrWhiteSpace($account)) {
        throw (
            "Das Token im Tenant '$TenantFqdn' ($ExpectedTenantId) enthält keine Kontokennung. " +
            'Bitte die Anmeldung mit dem vorgesehenen Konto wiederholen.'
        )
    }

    if (-not [string]::IsNullOrWhiteSpace($ExpectedAccount) -and
        -not [string]::Equals($account, $ExpectedAccount, $comparison)) {
        throw (
            "Die erneute Anmeldung im Tenant '$TenantFqdn' ($ExpectedTenantId) erfolgte als '$account'; erwartet " +
            "wird dasselbe Konto '$ExpectedAccount' wie bei der ersten Anmeldung. Der Tenant wird nicht " +
            'weiterverarbeitet.'
        )
    }

    $missingScopes = @($RequiredScopes | Where-Object { $Claims.Scopes -notcontains $_ })

    if ($missingScopes.Count -gt 0) {
        throw (
            "Voraussetzung nicht erfüllt: Im Tenant '$TenantFqdn' ($ExpectedTenantId) fehlen dem Token des Kontos " +
            "'$account' die vorab bereitgestellten Berechtigungen: $($missingScopes -join ', '). Die " +
            'Einwilligung wird vorab durch Atruvia bereitgestellt; das Skript fordert sie nicht an und erteilt ' +
            'sie nicht.'
        )
    }
}

function Connect-GovernanceTenant {
    <#
    .SYNOPSIS
        Meldet interaktiv an einem Tenant an (AzureApiEngine) und prüft das Token, bevor ein Graph-Aufruf folgt.
    .DESCRIPTION
        Die Anmeldung läuft im Browser über Connect-AzureApiEngine. Das Konto wählt der Operator; es werden keine
        Kontovorgaben übergeben. Vor dem Browserfenster steht auf der Konsole eine hervorgehobene Zeile (Tenant, Kontoart,
        Hinweis aufs Fenster; Write-SignInNotice). Danach werden die Claims im Speicher gelesen, "Signed in as <Konto> in
        <Tenant>" in die Logdatei geschrieben (auf der Konsole mit -Diagnostic) und Tenant, Anmeldeart und Scopes mit
        Assert-TokenIdentity geprüft; erst danach zeigt die Konsole "Angemeldet <Konto> · Tenant geprüft · N Scopes".
        Kommt kein Token zurück, steht "Sign-in did not complete for <Tenant>" im Log, und die Funktion bricht mit einer
        Meldung ab; der aufrufende Ablauf markiert den Tenant als Failed.
    .PARAMETER Session
        Sitzung aus New-GovernanceSession. Account und Claims werden nach erfolgreicher Prüfung gesetzt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $claims = $null
    $failure = $null
    $Session.SignInCount++
    $script:SignInTotals[[string] $Session.Kind]++

    # Die ausführliche Zeile steht in der Logdatei; auf der Konsole zeigt die hervorgehobene Zeile, was zu tun ist.
    Write-Log -Detail -Message (
        "Anmeldung am $($Session.Kind) $($Session.TenantFqdn): Bitte im Browser das Konto wählen und die " +
        'Anmeldung vollständig abschließen.'
    )
    Write-SignInNotice -Session $Session

    try {
        $connectParameters = @{
            Engine   = $Session.Engine
            TenantId = $Session.TenantId
            ClientId = $script:GraphCliClientId
        }
        $connection = Connect-AzureApiEngine @connectParameters

        if ($null -ne $connection) {
            $claims = Get-EngineTokenClaims -Engine $Session.Engine -TenantId $Session.TenantId
        }
    }
    catch {
        $failure = $_
    }

    if ($null -eq $claims) {
        Write-Log -Level WARN -Message "Sign-in did not complete for $($Session.TenantFqdn)"
        $detail = if ($null -ne $failure) {
            "Ursprünglicher Fehler: $(Protect-SensitiveText -Value $failure.Exception.Message)"
        }
        else {
            'Die Engine hat kein Token zurückgegeben.'
        }

        throw (
            "Die Anmeldung am Tenant '$($Session.TenantFqdn)' ($($Session.TenantId)) wurde nicht abgeschlossen; " +
            'es wurde kein Token ausgestellt. Das Anmeldefenster kann hinter anderen Fenstern liegen oder die ' +
            "Anmeldung wurde abgebrochen; danach MFA und Conditional Access prüfen. $detail"
        )
    }

    $accountText = if ([string]::IsNullOrWhiteSpace($claims.Account)) { '(account unavailable)' } else { $claims.Account }
    $tenantText = if ([string]::IsNullOrWhiteSpace($claims.TenantId)) { '(tenant unavailable)' } else { $claims.TenantId }
    Write-Log -Detail -Message "Signed in as $accountText in $tenantText"

    $identityParameters = @{
        Claims            = $claims
        ExpectedTenantId  = $Session.TenantId
        TenantFqdn        = $Session.TenantFqdn
        RequiredScopes    = $Session.RequiredScopes
        ForbiddenTenantId = $Session.ForbiddenTenantId
    }
    Assert-TokenIdentity @identityParameters

    $Session.Account = $claims.Account
    $Session.Claims = $claims
    # Erst nach der Prüfung: Die Zeile sagt, dass Tenant und Scopes geprüft sind (Zahl: die erforderlichen Scopes).
    Write-Log -Symbol Done -Message "Angemeldet $accountText $($script:ConsoleDot) Tenant geprüft $($script:ConsoleDot) $(@($Session.RequiredScopes).Count) Scopes"
}

# ---------------------------------------------------------------------------
# Sitzung
# ---------------------------------------------------------------------------

function New-GovernanceSession {
    <#
    .SYNOPSIS
        Erzeugt das Sitzungsobjekt eines Tenants (Master oder Member) für die Engine.
    .DESCRIPTION
        Die Sitzung hält Engine, Tenant, erforderliche Scopes sowie Konto und Claims des aktuellen Tokens. Die Tokens
        selbst liegen nur in der Engine im Arbeitsspeicher. ForbiddenRetryRemaining zählt die Wiederholungen bei
        HTTP 403, die Invoke-Graph nach einer Rollenaktivierung dieser Sitzung noch ausführen darf (zunächst 0).
        RoleName, RoleDefinitionId, RoleActivated, RoleDelegated (die Rolle steht über Delegation im Token; es gab keine
        PIM-Abfrage), RoleEndUtc, RoleReady, RoleSkippedByWhatIf und RolePlan (unter
        -WhatIf der Text, was mit der Rolle geschehen würde) halten das Ergebnis der Rollenvorbereitung
        (Initialize-GovernanceRole). OptionalScopes sind Scopes, deren Fehlen die Anmeldung nicht stoppt (Member:
        TenantGovernance-Relationship.ReadWrite.All für das Beenden). TerminationRoleName, TerminationRoleDefinitionId,
        TerminationRoleActivated, TerminationRoleDelegated, TerminationRoleEndUtc, TerminationRoleReady und
        TerminationRoleProblem halten die Rolle zum Beenden einer Beziehung, die in der Phase BEENDEN vorbereitet wird
        (Resolve-TerminationPrerequisite). FallbackWarnedRoles merkt bereits gemeldete Rückfall-Rollen dieser Sitzung,
        damit die Warnung zum Rückfall auf Global Administrator höchstens einmal je Rolle und Tenant erscheint.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Master', 'Member')]
        [string] $Kind,

        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [Parameter(Mandatory)]
        [string] $TenantId,

        [Parameter(Mandatory)]
        [string[]] $RequiredScopes,

        [string[]] $OptionalScopes = @(),

        [string] $ForbiddenTenantId = ''
    )

    return [pscustomobject]@{
        Kind                        = $Kind
        Engine                      = $Engine
        TenantFqdn                  = $TenantFqdn
        TenantId                    = ([guid] $TenantId).ToString('D')
        ForbiddenTenantId           = $ForbiddenTenantId
        RequiredScopes              = $RequiredScopes
        OptionalScopes              = $OptionalScopes
        Account                     = ''
        Claims                      = $null
        SignInCount                 = 0
        ForbiddenRetryRemaining     = 0
        RoleName                    = ''
        RoleDefinitionId            = ''
        RoleActivated               = $false
        RoleDelegated               = $false
        RoleEndUtc                  = $null
        RoleReady                   = $false
        RoleSkippedByWhatIf         = $false
        RolePlan                    = ''
        TerminationRoleName         = ''
        TerminationRoleDefinitionId = ''
        TerminationRoleActivated    = $false
        TerminationRoleDelegated    = $false
        TerminationRoleEndUtc       = $null
        TerminationRoleReady        = $false
        TerminationRoleProblem      = ''
        FallbackWarnedRoles         = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    }
}

function Use-GovernanceSession {
    <#
    .SYNOPSIS
        Führt einen Skriptblock im Kontext einer Governance-Sitzung aus; alle Graph-Aufrufe gehen an deren Tenant.
    .DESCRIPTION
        Invoke-Graph liest Tenant und Engine aus der aktiven Sitzung. Nur diese Funktion setzt die Sitzung; im
        finally-Block wird die vorherige wiederhergestellt, auch nach einem Fehler. Ohne aktive Sitzung stoppt
        Invoke-Graph mit einem Fehler, damit kein Aufruf im falschen Tenant landet. Rückgabewerte des Skriptblocks
        gelangen unverändert an den Aufrufer.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [scriptblock] $ScriptBlock
    )

    foreach ($propertyName in @('Engine', 'TenantId', 'TenantFqdn')) {
        if ($null -eq $Session.PSObject.Properties[$propertyName]) {
            throw "Ungültige Governance-Sitzung: Die Eigenschaft '$propertyName' fehlt."
        }
    }

    $previousSession = $script:ActiveSession
    $script:ActiveSession = $Session

    try {
        & $ScriptBlock
    }
    finally {
        $script:ActiveSession = $previousSession
    }
}

function Assert-ActiveSession {
    <#
    .SYNOPSIS
        Stellt sicher, dass genau die übergebene Sitzung aktiv ist, bevor Graph-Aufrufe für ihren Tenant folgen.
    .DESCRIPTION
        Funktionen, die eine Sitzung als Parameter erhalten und Graph-Aufrufe ausführen, laufen innerhalb von
        Use-GovernanceSession. Die Prüfung verhindert, dass ein Aufruf mit der Sitzung des Masters versehentlich im
        Tenant eines Members landet oder umgekehrt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    if (-not [object]::ReferenceEquals($script:ActiveSession, $Session)) {
        throw (
            "Der Aufruf für den Tenant '$($Session.TenantFqdn)' läuft nicht in der zugehörigen Governance-Sitzung. " +
            'Graph-Aufrufe müssen innerhalb von Use-GovernanceSession mit derselben Sitzung stehen.'
        )
    }
}

function Assert-SessionKind {
    <#
    .SYNOPSIS
        Stellt sicher, dass die aktive Sitzung die erwartete Art hat (Master oder Member), bevor ein Aufruf folgt.
    .DESCRIPTION
        Die Governance-Funktionen ohne Sitzungsparameter lesen oder schreiben im Tenant der aktiven Sitzung. Eine
        Einladung wird nur im Member angelegt, Einstellungen, Beziehungen und die Bestätigung der Einladung gehören
        in den Master. Die Prüfung verhindert, dass ein Aufruf im falschen Tenant landet; ohne aktive Sitzung
        stoppt sie ebenfalls.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Master', 'Member')]
        [string] $Kind,

        [Parameter(Mandatory)]
        [string] $Operation
    )

    $active = $script:ActiveSession

    if ($null -eq $active) {
        throw (
            "$Operation wurde ohne aktive Governance-Sitzung aufgerufen. Der Aufruf muss innerhalb von " +
            "Use-GovernanceSession mit der $Kind-Sitzung stehen."
        )
    }

    if ($active.Kind -ne $Kind) {
        throw (
            "$Operation gehört in die $Kind-Sitzung; aktiv ist aber die $($active.Kind)-Sitzung für den Tenant " +
            "'$($active.TenantFqdn)'. Der Aufruf wurde nicht gesendet."
        )
    }
}

# ---------------------------------------------------------------------------
# Microsoft Graph
# ---------------------------------------------------------------------------

$script:MasterForbiddenMessage = (
    "Zugriff verweigert (HTTP 403): Im Master greift keine ausreichende Verzeichnisrolle ('Tenant Governance " +
    "Administrator' oder 'Global Administrator'). Ist die Rolle in PIM aktiv, enthält das Zugriffstoken sie " +
    'möglicherweise nicht: Rollen stehen im Claim wids und werden nur bei der Ausstellung eines Tokens ' +
    'übernommen. Weitere mögliche Ursachen: PIM-Replikation noch ausstehend, Aktivierung durch -WhatIf ' +
    'übersprungen oder fehlende Administratoreinwilligung für die TenantGovernance-Berechtigungen.'
)
$script:MemberForbiddenMessage = (
    "Zugriff verweigert (HTTP 403): Im Member greift weder die Rolle 'Tenant Governance Administrator' noch " +
    "'Global Administrator'. Ist die Rolle in PIM aktiv, enthält das Zugriffstoken sie möglicherweise nicht " +
    '(Claim wids). Weitere mögliche Ursachen: PIM-Replikation noch ausstehend oder fehlende ' +
    'Administratoreinwilligung für TenantGovernance-Invitation.ReadWrite.All.'
)

function Get-GraphErrorText {
    <#
    .SYNOPSIS
        Liefert die Fehlermeldung und, falls vorhanden, den Fehlertext der Graph-Antwort als eine Zeichenfolge.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    $text = [string] $ErrorRecord.Exception.Message

    if ($ErrorRecord.ErrorDetails) {
        $text += ' ' + [string] $ErrorRecord.ErrorDetails.Message
    }

    return Protect-SensitiveText -Value $text
}

function Get-GraphHeaderValue {
    <#
    .SYNOPSIS
        Liest einen Response-Header fallunabhängig aus Hashtable, Dictionary oder PSObject.
    #>
    param(
        [AllowNull()]
        [object] $Headers,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $Headers) {
        return ''
    }

    if ($Headers -is [System.Collections.IDictionary]) {
        foreach ($key in $Headers.Keys) {
            if ([string] $key -ieq $Name) {
                return ([string[]] @($Headers[$key]) -join ',')
            }
        }
    }

    $property = $Headers.PSObject.Properties | Where-Object { $_.Name -ieq $Name } | Select-Object -First 1

    if ($null -ne $property) {
        return ([string[]] @($property.Value) -join ',')
    }

    if ($Headers -is [System.Collections.IEnumerable] -and $Headers -isnot [string]) {
        foreach ($item in @($Headers)) {
            $key = [string] (Get-SafeProperty -InputObject $item -Name 'Key')
            $value = Get-SafeProperty -InputObject $item -Name 'Value'

            if ($key -ieq $Name) {
                return ([string[]] @($value) -join ',')
            }
        }
    }

    return ''
}

function Get-GraphErrorInfo {
    <#
    .SYNOPSIS
        Extrahiert error.code und error.message aus einer Graph-Antwort oder einem ErrorRecord.
    #>
    param(
        [AllowNull()]
        [object] $Value,

        [string] $FallbackMessage = ''
    )

    $body = $Value

    if ($Value -is [System.Management.Automation.ErrorRecord]) {
        $body = Get-SafeProperty -InputObject $Value.ErrorDetails -Name 'Message'

        if ([string]::IsNullOrWhiteSpace([string] $body)) {
            $body = [string] $Value.Exception.Message
        }
    }
    elseif ($Value -is [System.Net.Http.HttpResponseMessage]) {
        try {
            $body = $Value.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        }
        catch {
            $body = $null
        }
    }

    if ($body -is [string]) {
        try {
            $body = $body | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            return [pscustomobject]@{
                Code    = ''
                Message = Protect-SensitiveText -Value ([string] $body)
            }
        }
    }

    $errorObject = Get-SafeProperty -InputObject $body -Name 'error'

    if ($null -eq $errorObject) {
        $errorObject = $body
    }

    $code = [string] (Get-SafeProperty -InputObject $errorObject -Name 'code')
    $message = [string] (Get-SafeProperty -InputObject $errorObject -Name 'message')

    if ([string]::IsNullOrWhiteSpace($message)) {
        $message = $FallbackMessage
    }

    return [pscustomobject]@{
        Code    = Protect-SensitiveText -Value $code
        Message = Protect-SensitiveText -Value $message
    }
}

function New-GraphHttpErrorRecord {
    <#
    .SYNOPSIS
        Erzeugt für eine HTTP-Fehlerantwort ein ErrorRecord mit Statuscode, error.code und error.message.
    .DESCRIPTION
        Get-GraphErrorText, Get-GraphErrorInfo und Test-GraphForbidden werten Fehler anhand dieses ErrorRecords aus.
    #>
    param(
        [Parameter(Mandatory)]
        [int] $StatusCode,

        [string] $Code,

        [string] $Message
    )

    $reason = try {
        ([System.Net.HttpStatusCode] $StatusCode).ToString()
    }
    catch {
        'Error'
    }
    $exception = [System.Net.Http.HttpRequestException]::new(
        "Response status code does not indicate success: $StatusCode ($reason)."
    )
    $errorId = if ([string]::IsNullOrWhiteSpace($Code)) { 'GraphHttpError' } else { $Code }
    $record = [System.Management.Automation.ErrorRecord]::new(
        $exception,
        $errorId,
        [System.Management.Automation.ErrorCategory]::InvalidOperation,
        $null
    )
    $record.ErrorDetails = [System.Management.Automation.ErrorDetails]::new(
        (@{ error = @{ code = $errorId; message = $Message } } | ConvertTo-Json -Compress)
    )

    return $record
}

function Test-GraphForbidden {
    <#
    .SYNOPSIS
        Erkennt einen HTTP-403-Fehler (Zugriff verweigert) einer Graph-Anfrage.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    $text = Get-GraphErrorText -ErrorRecord $ErrorRecord

    return [bool] ($text -match '(?i)\b403\b|Forbidden|Authorization_RequestDenied|AccessDenied|Insufficient privileges')
}

function Get-GraphStatusCode {
    <#
    .SYNOPSIS
        Liefert den HTTP-Statuscode, den Invoke-Graph an einem Fehler vermerkt hat; 0 ohne HTTP-Antwort.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    $data = $ErrorRecord.Exception.Data

    if ($null -ne $data -and $data.Contains('GraphStatusCode')) {
        return [int] $data['GraphStatusCode']
    }

    return 0
}

function Get-GraphFailureMessage {
    <#
    .SYNOPSIS
        Bildet aus einem Graph-Fehler eine lesbare Meldung; HTTP 403 wird durch den übergebenen Hinweis ergänzt.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord,

        [string] $ForbiddenMessage = ''
    )

    if ($ForbiddenMessage -and (Test-GraphForbidden -ErrorRecord $ErrorRecord)) {
        $errorInfo = Get-GraphErrorInfo -Value $ErrorRecord
        $actual = "error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'"

        return "Microsoft Graph meldet HTTP 403: $actual. Mögliche Ursachen (Hinweise): $ForbiddenMessage"
    }

    return (Get-GraphErrorText -ErrorRecord $ErrorRecord).Trim()
}

function Invoke-Graph {
    <#
    .SYNOPSIS
        Führt eine Graph-Anfrage über die AzureApiEngine aus (einzige Stelle mit Invoke-AzureApiRequest).
    .DESCRIPTION
        Tenant und Engine stammen aus der aktiven Sitzung (Use-GovernanceSession); ohne Sitzung stoppt die Funktion
        mit einem Fehler. Unter -WhatIf sind nur lesende Aufrufe (GET) zulässig.

        Die Engine versucht jede Anfrage genau einmal. Die gezielten Wiederholungen liegen hier:
          - HTTP 429 (Drosselung),
          - der Fehler "Group <id> does not exist" (frisch angelegte Gruppen sind dem Governance-Dienst kurz
            unbekannt),
          - HTTP 404 beim Lesen von governanceInvitations und governanceRequests (Propagation nach dem Anlegen),
          - einmalig HTTP 403 auf /tenantGovernance/-Aufrufe nach einer Rollenaktivierung dieser Sitzung
            (Verzeichnisreplikation; siehe ForbiddenRetryRemaining der Sitzung).
        Wartezeit 4, 8, 16, danach 30 Sekunden, höchstens 7 Versuche; Retry-After wird nicht ausgewertet. Jeder
        andere Fehler, auch ein gewöhnliches HTTP 403, wird sofort weitergegeben.

        Ein geöffneter Schutzschalter (Circuit Breaker) der Engine und Übertragungsfehler ohne HTTP-Antwort führen
        nicht zu Wiederholungen, sondern zu einem Fehler mit klarer Meldung. Fehler mit HTTP-Antwort werden als
        ErrorRecord mit Statuscode, error.code und error.message ausgelöst; Get-GraphErrorText und
        Get-GraphErrorInfo werten sie aus.
    .PARAMETER Body
        Optional. Wird mit ConvertTo-Json (Tiefe 30) als application/json gesendet; ein Text gilt als fertiges JSON.
    .PARAMETER Headers
        Optional. Zusätzliche Anfrage-Header.
    .OUTPUTS
        Der Antwortkörper als PSObject (bei Listen mit value und @odata.nextLink); bei HTTP 204 nichts.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PATCH')]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Uri,

        [object] $Body,

        [hashtable] $Headers
    )

    $session = $script:ActiveSession

    if ($null -eq $session) {
        throw (
            'Invoke-Graph wurde ohne aktive Governance-Sitzung aufgerufen. Jeder Graph-Aufruf muss innerhalb von ' +
            'Use-GovernanceSession laufen, damit der Tenant eindeutig ist.'
        )
    }

    if ($WhatIfPreference -and $Method -ne 'GET') {
        throw "Unter -WhatIf sind nur lesende Graph-Aufrufe zulässig; $Method $Uri wurde nicht gesendet."
    }

    $requestParameters = @{
        Engine         = $session.Engine
        TenantId       = $session.TenantId
        Url            = $Uri
        Method         = $Method
        TimeoutSeconds = $script:GraphRequestTimeoutSeconds
    }

    if ($PSBoundParameters.ContainsKey('Body')) {
        $requestParameters.Body = if ($Body -is [string]) {
            $Body
        }
        else {
            ConvertTo-Json -InputObject $Body -Depth 30 -Compress
        }
    }

    if ($PSBoundParameters.ContainsKey('Headers')) {
        $requestParameters.Headers = $Headers
    }

    # Frisch angelegte Einladungen und Requests sind für Lesezugriffe zunächst nicht überall sichtbar.
    $propagationRead = ($Method -eq 'GET') -and ($Uri -match '/tenantGovernance/governance(Invitations|Requests)')
    $tenantGovernanceCall = $Uri -match '/tenantGovernance/'
    $maximumAttempts = $script:GraphMaximumAttempts
    $maximumRetries = $maximumAttempts - 1

    for ($attempt = 1; $attempt -le $maximumAttempts; $attempt++) {
        try {
            $results = @(Invoke-AzureApiRequest @requestParameters)
        }
        catch {
            $detail = Protect-SensitiveText -Value $_.Exception.Message

            throw (
                "Die Anfrage $Method $Uri an Microsoft Graph wurde nicht abgeschlossen (Zeitüberschreitung nach " +
                "$($script:GraphRequestTimeoutSeconds) Sekunden oder Abbruch): $detail"
            )
        }

        $failed = @($results | Where-Object { -not $_.Success })
        $reference = if ($failed.Count -gt 0) {
            $failed[0]
        }
        elseif ($results.Count -gt 0) {
            $results[0]
        }
        else {
            $null
        }

        if ($null -eq $reference) {
            throw "Die AzureApiEngine hat keine Antwort für $Method $Uri geliefert."
        }

        if ($reference.Success) {
            return $reference.Body
        }

        $statusCode = [int] $reference.StatusCode
        $engineError = Protect-SensitiveText -Value $reference.Error

        if ($statusCode -eq 0 -and $engineError -match 'Circuit breaker is open') {
            throw (
                "Der Schutzschalter (Circuit Breaker) der AzureApiEngine ist für den Tenant '$($session.TenantFqdn)' " +
                'geöffnet, nachdem mehrere Anfragen nacheinander mit einem HTTP-Fehler endeten. ' +
                "$Method $Uri wurde nicht gesendet; es erfolgt kein erneuter Versuch."
            )
        }

        if ($statusCode -eq 0) {
            throw (
                "Microsoft Graph war nicht erreichbar oder die Anfrage wurde abgebrochen ($Method $Uri): " +
                "$engineError"
            )
        }

        $fallbackMessage = if ($engineError) { $engineError } else { "HTTP $statusCode" }
        $errorInfo = Get-GraphErrorInfo -Value $reference.Body -FallbackMessage $fallbackMessage
        $message = $errorInfo.Message

        if ($message.Length -gt 600) {
            $message = $message.Substring(0, 600) + '…'
        }

        $requestId = Get-GraphHeaderValue -Headers $reference.Headers -Name 'request-id'

        if ($requestId) {
            $message += " (request-id: $requestId)"
        }

        $record = New-GraphHttpErrorRecord -StatusCode $statusCode -Code $errorInfo.Code -Message $message
        $record.Exception.Data['GraphStatusCode'] = $statusCode
        $errorText = Get-GraphErrorText -ErrorRecord $record

        $throttled = $statusCode -eq 429
        # Frisch angelegte Gruppen sind dem Governance-Dienst erst nach einiger Zeit bekannt.
        $groupNotReplicated = $errorText -match '(?i)Group\s+[0-9a-f-]{36}\s+does not exist'
        $notYetVisible = $propagationRead -and ($statusCode -eq 404)
        $forbiddenAfterActivation = (
            $statusCode -eq 403 -and $tenantGovernanceCall -and [int] $session.ForbiddenRetryRemaining -gt 0
        )
        $retryable = $throttled -or $groupNotReplicated -or $notYetVisible -or $forbiddenAfterActivation

        if (-not $retryable -or $attempt -eq $maximumAttempts) {
            throw $record
        }

        $delay = [int] [Math]::Min($script:GraphMaximumDelaySeconds, [Math]::Pow(2, $attempt + 1))

        if ($throttled) {
            $reason = 'Graph-Drosselung erkannt'
        }
        elseif ($groupNotReplicated) {
            $reason = 'Eine neu angelegte Gruppe ist noch nicht repliziert'
        }
        elseif ($notYetVisible) {
            $reason = 'Die Ressource ist noch nicht sichtbar (Propagation)'
        }
        else {
            $session.ForbiddenRetryRemaining = [int] $session.ForbiddenRetryRemaining - 1
            $reason = 'HTTP 403 kurz nach der PIM-Rollenaktivierung (Verzeichnisreplikation); einmaliger weiterer Versuch'
        }

        Write-Log -Level WARN -Message "$reason. Erneuter Versuch in $delay Sekunden ($attempt/$maximumRetries)."
        Start-Sleep -Seconds $delay
    }
}

function Get-GraphCollection {
    <#
    .SYNOPSIS
        Liest alle Seiten einer Graph-Liste (@odata.nextLink) und liefert die Elemente.
    .DESCRIPTION
        Aufruf immer mit @(...), damit auch eine leere oder einelementige Liste ein Array ergibt.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Uri,

        [hashtable] $Headers
    )

    $pageUri = $Uri

    while ($pageUri) {
        $requestParameters = @{
            Method = 'GET'
            Uri    = $pageUri
        }

        if ($PSBoundParameters.ContainsKey('Headers')) {
            $requestParameters.Headers = $Headers
        }

        $page = Invoke-Graph @requestParameters

        foreach ($item in @(Get-SafeArray -InputObject $page -Name 'value')) {
            $item
        }

        $nextLink = Get-SafeProperty -InputObject $page -Name '@odata.nextLink'
        $pageUri = if ($nextLink) { [string] $nextLink } else { $null }
    }
}

# ---------------------------------------------------------------------------
# PIM-Rollenprüfung und Selbstaktivierung (Microsoft Graph v1.0)
# ---------------------------------------------------------------------------

function Get-SignedInPrincipalId {
    <#
    .SYNOPSIS
        Ermittelt die Objekt-ID (principalId) des angemeldeten Kontos über GET /v1.0/me.
    .DESCRIPTION
        Bei gruppenbasierten PIM-Berechtigungen (GOV-PIE-*) kann principalId auf der Berechtigungsinstanz auf die
        Gruppe zeigen; selfActivate verlangt jedoch immer die Objekt-ID des angemeldeten Benutzers.
    #>
    $me = Invoke-Graph -Method GET -Uri ($script:MeEndpoint + '?$select=id,userPrincipalName')
    $principalId = [string] (Get-SafeProperty -InputObject $me -Name 'id')

    if ($principalId -notmatch $script:GuidPattern) {
        throw 'Die Objekt-ID des angemeldeten Kontos konnte über /me nicht ermittelt werden.'
    }

    return [pscustomobject]@{
        Id                = $principalId
        UserPrincipalName = [string] (Get-SafeProperty -InputObject $me -Name 'userPrincipalName')
    }
}

function Test-ScheduleInstanceValid {
    <#
    .SYNOPSIS
        Prüft, ob eine aktive oder berechtigte PIM-Zeitplaninstanz aktuell gültig und tenantweit ('/') ist.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Instance,

        [DateTime] $ReferenceUtc = [DateTime]::UtcNow
    )

    $scopeId = [string] (Get-SafeProperty -InputObject $Instance -Name 'directoryScopeId')

    if ($scopeId -and $scopeId -ne '/') {
        return $false
    }

    $startUtc = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Instance -Name 'startDateTime')

    if ($null -ne $startUtc -and $startUtc -gt $ReferenceUtc.AddMinutes(2)) {
        return $false
    }

    $endUtc = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Instance -Name 'endDateTime')

    if ($null -ne $endUtc -and $endUtc -le $ReferenceUtc) {
        return $false
    }

    return $true
}

function ConvertTo-ScheduleRoleEntry {
    <#
    .SYNOPSIS
        Liest roleDefinitionId, Rollenname, assignmentType sowie Beginn und Ende aus einer PIM-Zeitplaninstanz mit
        expandiertem roleDefinition.
    .DESCRIPTION
        Der Rollenname stammt aus dem expandierten roleDefinition ($expand=roleDefinition($select=id,displayName)).
        Es gibt keine fest hinterlegten Rollen-IDs: Fehlt der Anzeigename, bleibt RoleName leer, und die Instanz
        passt zu keiner gesuchten Rolle. AssignmentType ist bei aktiven Instanzen 'Activated' (die Zuweisung entstand
        durch die Aktivierung einer berechtigten Rolle) oder 'Assigned' (direkt als aktiv zugewiesen); fehlt das Feld,
        bleibt der Wert leer.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Instance
    )

    $roleDefinition = Get-SafeProperty -InputObject $Instance -Name 'roleDefinition'
    $roleDefinitionId = [string] (Get-SafeProperty -InputObject $Instance -Name 'roleDefinitionId')

    if (-not $roleDefinitionId -and $null -ne $roleDefinition) {
        $roleDefinitionId = [string] (Get-SafeProperty -InputObject $roleDefinition -Name 'id')
    }

    $displayName = ''

    if ($null -ne $roleDefinition) {
        $displayName = [string] (Get-SafeProperty -InputObject $roleDefinition -Name 'displayName')
    }

    $directoryScopeId = [string] (Get-SafeProperty -InputObject $Instance -Name 'directoryScopeId')

    if ([string]::IsNullOrWhiteSpace($directoryScopeId)) {
        $directoryScopeId = '/'
    }

    return [pscustomobject]@{
        InstanceId       = [string] (Get-SafeProperty -InputObject $Instance -Name 'id')
        RoleDefinitionId = $roleDefinitionId
        RoleName         = $displayName
        DirectoryScopeId = $directoryScopeId
        MemberType       = [string] (Get-SafeProperty -InputObject $Instance -Name 'memberType')
        AssignmentType   = [string] (Get-SafeProperty -InputObject $Instance -Name 'assignmentType')
        StartUtc         = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Instance -Name 'startDateTime')
        EndUtc           = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Instance -Name 'endDateTime')
    }
}

function Get-GovernanceRoleInstance {
    <#
    .SYNOPSIS
        Liest die aktiven oder berechtigten PIM-Zuweisungen des angemeldeten Kontos für die Governance-Rollen.
    .DESCRIPTION
        Ein Aufruf liest die vollständige Liste über v1.0 roleAssignmentScheduleInstances bzw.
        roleEligibilityScheduleInstances mit filterByCurrentUser(on='principal') (direkt und über Gruppen geerbt)
        und liefert die aktuell gültigen, tenantweiten Einträge der beiden Rollen 'Tenant Governance Administrator'
        und 'Global Administrator'. Mit -IncludeTerminationRole liefert sie zusätzlich die Einträge der Rolle 'Tenant
        Governance Relationship Administrator', die das Beenden einer Beziehung braucht. Die Rollen-IDs stammen aus dem
        expandierten roleDefinition (Anzeigename); es gibt weder fest hinterlegte IDs noch eine Rollenauswahl durch den
        Aufrufer. Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Active', 'Eligible')]
        [string] $Kind,

        [switch] $IncludeTerminationRole
    )

    $endpoint = if ($Kind -eq 'Active') {
        $script:RoleAssignmentInstancesEndpoint
    }
    else {
        $script:RoleEligibilityInstancesEndpoint
    }
    $uri = $endpoint + '?$expand=roleDefinition($select=id,displayName)'
    $now = [DateTime]::UtcNow
    $roleNames = @($script:GovernanceRoleNames)

    if ($IncludeTerminationRole) {
        $roleNames += $script:TerminationRoleName
    }

    foreach ($instance in @(Get-GraphCollection -Uri $uri)) {
        if ($null -eq $instance -or -not (Test-ScheduleInstanceValid -Instance $instance -ReferenceUtc $now)) {
            continue
        }

        $entry = ConvertTo-ScheduleRoleEntry -Instance $instance

        foreach ($governanceRoleName in $roleNames) {
            if ($entry.RoleName -and [string]::Equals($entry.RoleName, $governanceRoleName, [System.StringComparison]::OrdinalIgnoreCase)) {
                $entry
                break
            }
        }
    }
}

function Resolve-GovernanceRole {
    <#
    .SYNOPSIS
        Wählt die Rolle in fester Reihenfolge; die Funktion liest nichts und ist für Master und Member gleich.
    .DESCRIPTION
        Reihenfolge je Tenant:
          a. 'Tenant Governance Administrator' aktiv: verwenden (UseActive).
          b. 'Tenant Governance Administrator' berechtigt: aktivieren (Activate).
          c. 'Global Administrator' aktiv: verwenden (UseActive).
          d. 'Global Administrator' berechtigt: aktivieren (Activate), IsFallback ist dann gesetzt.
          e. Keine der Rollen: Decision None.
        Sind beide Rollen nur berechtigt, wird 'Tenant Governance Administrator' aktiviert. Ist 'Tenant Governance
        Administrator' nur berechtigt und 'Global Administrator' aktiv, wird ebenfalls 'Tenant Governance
        Administrator' aktiviert und 'Global Administrator' nicht verwendet. Die Einträge stammen aus
        Get-GovernanceRoleInstance. Mit -RoleOrder gilt dieselbe Reihenfolge für eine andere Rollenfolge (zum Beenden
        einer Beziehung: 'Tenant Governance Relationship Administrator', dann 'Global Administrator'); IsFallback gilt
        dann für jede Rolle nach der ersten.
    .OUTPUTS
        PSCustomObject mit Decision, RoleName, RoleDefinitionId, DirectoryScopeId, IsFallback, Entry und
        ActiveEntries (bei UseActive alle aktiven Einträge der gewählten Rolle).
    #>
    param(
        [object[]] $ActiveRoles = @(),

        [object[]] $EligibleRoles = @(),

        [string[]] $RoleOrder = $script:GovernanceRoleNames
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    foreach ($governanceRoleName in $RoleOrder) {
        $active = @($ActiveRoles | Where-Object { [string]::Equals([string] $_.RoleName, $governanceRoleName, $comparison) })
        $eligible = @($EligibleRoles | Where-Object { [string]::Equals([string] $_.RoleName, $governanceRoleName, $comparison) })
        $decision = ''
        $entry = $null

        if ($active.Count -gt 0) {
            $decision = 'UseActive'
            $entry = $active[0]
        }
        elseif ($eligible.Count -gt 0) {
            $decision = 'Activate'
            $entry = $eligible[0]
        }

        if ($decision) {
            return [pscustomobject]@{
                Decision         = $decision
                RoleName         = $governanceRoleName
                RoleDefinitionId = [string] $entry.RoleDefinitionId
                DirectoryScopeId = [string] $entry.DirectoryScopeId
                IsFallback       = ($governanceRoleName -ne $RoleOrder[0])
                Entry            = $entry
                ActiveEntries    = if ($decision -eq 'UseActive') { $active } else { @() }
            }
        }
    }

    return [pscustomobject]@{
        Decision         = 'None'
        RoleName         = ''
        RoleDefinitionId = ''
        DirectoryScopeId = ''
        IsFallback       = $false
        Entry            = $null
        ActiveEntries    = @()
    }
}

function Register-GovernanceRoleId {
    <#
    .SYNOPSIS
        Merkt sich die ID einer Governance-Rolle (Anzeigename -> ID) aus einer Abfrage der Master-Sitzung.
    .DESCRIPTION
        Gemerkt werden nur 'Tenant Governance Administrator', 'Global Administrator' und 'Tenant Governance
        Relationship Administrator' (Anzeigename ohne Beachtung der Groß-/Kleinschreibung) mit einer gültigen GUID;
        alles andere ignoriert die Funktion. Die ID stammt immer aus einer Antwort von Graph, nie aus dem Skript. Die
        erste gemerkte ID einer Rolle bleibt. Aufrufer sind die Abfragen, die der Master ohnehin ausführt: die
        PIM-Zuweisungen des Kontos (Initialize-GovernanceRole), die Snapshots der Beziehungen
        (Get-GovernanceRelationship) und die Policy Templates (Get-ManagedTemplate).
    #>
    param(
        [string] $Name,

        [string] $Id
    )

    if ([string]::IsNullOrWhiteSpace($Name) -or $Id -notmatch $script:GuidPattern) {
        return
    }

    foreach ($governanceRoleName in $script:KnownRoleNames) {
        if (-not [string]::Equals($Name.Trim(), $governanceRoleName, [System.StringComparison]::OrdinalIgnoreCase)) {
            continue
        }

        if (-not $script:GovernanceRoleIds.ContainsKey($governanceRoleName)) {
            $script:GovernanceRoleIds[$governanceRoleName] = $Id.ToLowerInvariant()
        }

        return
    }
}

function Register-SnapshotRoleId {
    <#
    .SYNOPSIS
        Merkt sich die Governance-Rollen aus einem Template oder dem Snapshot einer Beziehung.
    .DESCRIPTION
        delegatedAdministrationRoleAssignments nennt je Zuweisung in roleTemplates den Anzeigenamen (name) und die ID (id)
        der Rolle, die der Master einer seiner Gruppen im Member gewährt. Register-GovernanceRoleId übernimmt daraus die
        beiden Governance-Rollen. Ein fehlender Snapshot oder fehlende Felder ergeben nichts.
    #>
    param(
        [AllowNull()]
        [object] $Snapshot
    )

    foreach ($assignment in @(Get-SafeArray -InputObject $Snapshot -Name 'delegatedAdministrationRoleAssignments')) {
        foreach ($roleTemplate in @(Get-SafeArray -InputObject $assignment -Name 'roleTemplates')) {
            $templateName = [string] (Get-SafeProperty -InputObject $roleTemplate -Name 'name')
            $templateId = [string] (Get-SafeProperty -InputObject $roleTemplate -Name 'id')
            Register-GovernanceRoleId -Name $templateName -Id $templateId
        }
    }
}

function Test-MasterAccount {
    <#
    .SYNOPSIS
        Prüft am Token, ob das Konto aus dem Master-Tenant stammt und sich bei einem anderen Tenant (dem Member) anmeldet.
    .DESCRIPTION
        Maßgeblich ist HomeTenantId der Claims (ConvertFrom-AccessToken): der Tenant aus dem Claim idp, ohne idp der
        Tenant des Tokens. Ein Master-Konto trägt im Member-Token den idp des Masters. Konten eines anderen Tenants,
        Gäste mit einem Microsoft-Konto (idp ohne Tenant-ID) und Claims ohne HomeTenantId gelten nicht als Master-Konto
        und behalten den Weg über PIM. Das Token allein unterscheidet ein Master-Konto ohne Benutzerobjekt (delegierter
        Administrator) nicht von einem Gast des Masters mit Benutzerobjekt; beide gelten als Master-Konto. Die Prüfung
        liest nur das Token und ruft nichts auf.
    .PARAMETER MasterTenantId
        Tenant-ID des Masters (bei einer Member-Sitzung ForbiddenTenantId).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Claims,

        [string] $MasterTenantId
    )

    $homeTenantId = [string] (Get-SafeProperty -InputObject $Claims -Name 'HomeTenantId')

    if ([string]::IsNullOrWhiteSpace($MasterTenantId)) {
        return $false
    }

    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    if ([string]::Equals($homeTenantId, [string] $Claims.TenantId, $comparison)) {
        return $false
    }

    return [string]::Equals($homeTenantId, $MasterTenantId, $comparison)
}

function Resolve-DelegatedRole {
    <#
    .SYNOPSIS
        Sucht im Claim wids die Governance-Rolle, die ein Konto im Member über eine Delegation des Masters trägt.
    .DESCRIPTION
        Liest nichts und ruft nichts auf. Die feste Reihenfolge bleibt wie bei Resolve-GovernanceRole: 'Tenant
        Governance Administrator', sonst 'Global Administrator' (IsFallback). Verglichen werden die Rollen-IDs, die die
        Master-Sitzung gemerkt hat (Register-GovernanceRoleId), ohne Beachtung der Groß-/Kleinschreibung mit den IDs
        im Claim wids. Eine Rolle, deren ID die Master-Sitzung nicht ermitteln konnte, findet die Funktion nicht. Mit
        -RoleOrder sucht sie in einer anderen Reihenfolge (zum Beenden einer Beziehung: 'Tenant Governance Relationship
        Administrator', sonst 'Global Administrator'); IsFallback gilt dann für jede Rolle nach der ersten.
    .OUTPUTS
        PSCustomObject mit Decision (Delegated oder None), RoleName, RoleDefinitionId und IsFallback.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Claims,

        [string[]] $RoleOrder = $script:GovernanceRoleNames
    )

    $widIds = @(Get-SafeArray -InputObject $Claims -Name 'Wids' | ForEach-Object { ([string] $_).ToLowerInvariant() })

    foreach ($governanceRoleName in $RoleOrder) {
        $roleId = [string] $script:GovernanceRoleIds[$governanceRoleName]

        if ($roleId -and $widIds -contains $roleId.ToLowerInvariant()) {
            return [pscustomobject]@{
                Decision         = 'Delegated'
                RoleName         = $governanceRoleName
                RoleDefinitionId = $roleId
                IsFallback       = ($governanceRoleName -ne $RoleOrder[0])
            }
        }
    }

    return [pscustomobject]@{
        Decision         = 'None'
        RoleName         = ''
        RoleDefinitionId = ''
        IsFallback       = $false
    }
}

function Test-NoUserObjectFailure {
    <#
    .SYNOPSIS
        Erkennt die Ablehnung, mit der Graph ein Konto ohne Benutzerobjekt im Tenant abweist.
    .DESCRIPTION
        HTTP 400 mit "Current authenticated context is not valid for this request ... /me requires a signed-in user".
        So antwortet Graph auf /me und auf die PIM-Abfragen, wenn sich ein delegierter Administrator aus dem Master
        im Member anmeldet.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    if ((Get-GraphStatusCode -ErrorRecord $ErrorRecord) -ne 400) {
        return $false
    }

    return [bool] ((Get-GraphErrorText -ErrorRecord $ErrorRecord) -match $script:NoUserObjectPattern)
}

function Get-RoleEndUtc {
    <#
    .SYNOPSIS
        Liefert das späteste Ende (UTC) unter allen aktiven Einträgen einer Rolle; $null bedeutet unbefristet.
    .DESCRIPTION
        Eine Rolle kann über mehrere aktive Zuweisungen bestehen, direkt und über Gruppen. Das späteste Ende zählt.
        Hat eine der Zuweisungen kein Ende, ist die Rolle unbefristet und begrenzt die Laufzeit nicht.
    #>
    param(
        [object[]] $Entries = @()
    )

    $latest = $null

    foreach ($entry in @($Entries)) {
        if ($null -eq $entry) {
            continue
        }

        if ($null -eq $entry.EndUtc) {
            return $null
        }

        if ($null -eq $latest -or $entry.EndUtc -gt $latest) {
            $latest = $entry.EndUtc
        }
    }

    return $latest
}

function Get-RoleLifetime {
    <#
    .SYNOPSIS
        Rechnet die Restlaufzeit einer aktiven Rolle aus dem spätesten Ende (endDateTime) aller aktiven Einträge.
    .DESCRIPTION
        Wie Get-RoleEndUtc: Hat eine der Zuweisungen kein Ende, ist die Rolle unbefristet; EndUtc und Minutes sind dann
        $null, und TooShort ist $false. Sonst ist Minutes die auf ganze Minuten abgerundete Restlaufzeit, und TooShort
        gilt, wenn weniger als -MinimumMinutes (Standard 15) bleiben. Die Funktion liest nichts; das Token zählt hier nicht.
    .OUTPUTS
        PSCustomObject mit EndUtc, Minutes und TooShort.
    #>
    param(
        [object[]] $Entries = @(),

        [int] $MinimumMinutes = $script:MinimumRemainingMinutes,

        [DateTime] $ReferenceUtc = [DateTime]::UtcNow
    )

    $endUtc = Get-RoleEndUtc -Entries $Entries

    if ($null -eq $endUtc) {
        return [pscustomobject]@{
            EndUtc   = $null
            Minutes  = $null
            TooShort = $false
        }
    }

    $remaining = ([DateTime] $endUtc).ToUniversalTime() - $ReferenceUtc

    return [pscustomobject]@{
        EndUtc   = $endUtc
        Minutes  = [Math]::Max(0, [int] [Math]::Floor($remaining.TotalMinutes))
        TooShort = ($remaining.TotalMinutes -lt $MinimumMinutes)
    }
}

function Get-RoleActivatedMinutes {
    <#
    .SYNOPSIS
        Rechnet die Dauer der neuen aktiven Zuweisung einer Rolle (Ende minus Beginn) in ganzen Minuten.
    .DESCRIPTION
        Sendet das Skript keine eigene Dauer, legt der Tenant sie fest; sie zeigt sich nur am Ende der entstandenen
        aktiven Zuweisung. Maßgeblich ist der Eintrag mit dem spätesten Ende, auf ganze Minuten gerundet. Fehlt sein
        Beginn, zählt die Zeit von -ReferenceUtc bis zum Ende. Ohne Ende (unbefristet) ist das Ergebnis $null.
    #>
    param(
        [object[]] $Entries = @(),

        [DateTime] $ReferenceUtc = [DateTime]::UtcNow
    )

    $latest = $null

    foreach ($entry in @($Entries)) {
        if ($null -eq $entry) {
            continue
        }

        if ($null -eq $entry.EndUtc) {
            return $null
        }

        if ($null -eq $latest -or $entry.EndUtc -gt $latest.EndUtc) {
            $latest = $entry
        }
    }

    if ($null -eq $latest) {
        return $null
    }

    $from = if ($null -ne $latest.StartUtc) { ([DateTime] $latest.StartUtc).ToUniversalTime() } else { $ReferenceUtc }
    $span = ([DateTime] $latest.EndUtc).ToUniversalTime() - $from

    return [Math]::Max(0, [int] [Math]::Round($span.TotalMinutes))
}

function Assert-RoleRenewable {
    <#
    .SYNOPSIS
        Stoppt mit einer klaren Meldung, wenn eine bald ablaufende aktive Rolle nicht erneuert werden darf.
    .DESCRIPTION
        Erneuert wird nur eine per PIM aktivierte Rolle: Alle aktiven Einträge der Rolle müssen den assignmentType
        'Activated' tragen. Eine direkt als aktiv zugewiesene Rolle ('Assigned') erneuert das Skript nicht, und ein
        fehlender oder anderer Wert gilt als nicht erkennbar und stoppt ebenso. Außerdem erlaubt PIM das Deaktivieren
        erst 5 Minuten nach dem Beginn der Aktivierung (maßgeblich ist der späteste Beginn; fehlt er, ist es nicht
        erkennbar). Davor stoppt die Funktion, nennt die verbleibende Wartezeit und deaktiviert nichts.
    .PARAMETER Lifetime
        Ergebnis von Get-RoleLifetime für dieselben Einträge.
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Entries,

        [Parameter(Mandatory)]
        [object] $Lifetime,

        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [DateTime] $ReferenceUtc = [DateTime]::UtcNow
    )

    $roleText = [string] $Entries[0].RoleName
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $notActivated = @($Entries | Where-Object { -not [string]::Equals([string] $_.AssignmentType, 'Activated', $comparison) })
    $endsIn = "endet in $($Lifetime.Minutes) Minuten (erforderlich sind mindestens $($script:MinimumRemainingMinutes))"

    if ($notActivated.Count -gt 0) {
        $types = @($notActivated | ForEach-Object { [string] $_.AssignmentType } | Select-Object -Unique)
        $reason = if ($types.Count -eq 1 -and [string]::Equals($types[0], 'Assigned', $comparison)) {
            "Sie ist direkt als aktiv zugewiesen (assignmentType 'Assigned') und wurde nicht per PIM aktiviert."
        }
        else {
            $shown = @($types | ForEach-Object { if ([string]::IsNullOrWhiteSpace($_)) { 'leer' } else { "'$_'" } }) -join ', '
            "Ob sie per PIM aktiviert wurde, ist nicht erkennbar (assignmentType $shown)."
        }

        throw (
            "Die Rolle '$roleText' in '$TenantFqdn' ist aktiv, $endsIn, und das Skript kann sie nicht erneuern. " +
            "$reason Das Skript erneuert nur PIM-Aktivierungen (assignmentType 'Activated'). Ein Administrator muss " +
            'die Zuweisung verlängern, oder die Rolle muss in PIM als berechtigt (eligible) zugewiesen werden. Es ' +
            'wurde nichts deaktiviert; der Tenant wird nicht weiterverarbeitet.'
        )
    }

    $starts = @($Entries | ForEach-Object { $_.StartUtc })

    if ($starts -contains $null) {
        throw (
            "Die Rolle '$roleText' in '$TenantFqdn' ist aktiv und $endsIn. Der Beginn der Aktivierung ist nicht " +
            'lesbar (startDateTime fehlt); ob PIM das Deaktivieren schon erlaubt (frühestens ' +
            "$($script:PimMinimumActivationAgeMinutes) Minuten nach der Aktivierung), ist nicht erkennbar. Das " +
            'Skript erneuert die Rolle deshalb nicht. Es wurde nichts deaktiviert; der Tenant wird nicht ' +
            'weiterverarbeitet.'
        )
    }

    $startUtc = ([DateTime] ($starts | Sort-Object -Descending | Select-Object -First 1)).ToUniversalTime()
    $age = $ReferenceUtc - $startUtc

    if ($age.TotalMinutes -lt $script:PimMinimumActivationAgeMinutes) {
        $ageMinutes = [Math]::Max(0, [int] [Math]::Floor($age.TotalMinutes))
        $waitMinutes = [int] [Math]::Ceiling($script:PimMinimumActivationAgeMinutes - $age.TotalMinutes)

        throw (
            "Die Rolle '$roleText' in '$TenantFqdn' wurde erst vor $ageMinutes Minuten aktiviert (Beginn " +
            "$(Format-UtcAndLocalTime -Utc $startUtc)) und $endsIn. PIM erlaubt das Deaktivieren frühestens " +
            "$($script:PimMinimumActivationAgeMinutes) Minuten nach der Aktivierung; das Skript kann die Rolle " +
            "deshalb jetzt nicht erneuern. Bitte noch $waitMinutes Minuten warten und das Skript dann erneut " +
            'starten. Es wurde nichts deaktiviert; der Tenant wird nicht weiterverarbeitet.'
        )
    }
}

function Assert-RenewalRequested {
    <#
    .SYNOPSIS
        Stoppt vor dem Deaktivieren, wenn der Operator die Erneuerung nicht mit -RenewExpiringRole erlaubt hat.
    .DESCRIPTION
        Das Deaktivieren einer aktiven Rolle nimmt das Skript nur auf ausdrücklichen Wunsch vor. Ohne -RenewExpiringRole
        stoppt es mit dem Hinweis, die Rolle im Entra Admin Center zu deaktivieren und das Skript erneut zu starten (es
        aktiviert die Rolle dann selbst), und deaktiviert nichts. Die Funktion läuft nach Assert-RoleRenewable: Nur eine
        Rolle, die sich im Portal deaktivieren lässt (PIM-Aktivierung, mindestens 5 Minuten alt), bekommt diesen Hinweis.
    .PARAMETER Lifetime
        Ergebnis von Get-RoleLifetime für die aktiven Einträge der Rolle.
    .PARAMETER RoleEntry
        Der aufgelöste Rolleneintrag (Resolve-GovernanceRole); er liefert den Rollennamen für die Meldung.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Lifetime,

        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [switch] $RenewExpiringRole
    )

    if ($RenewExpiringRole) {
        return
    }

    $roleText = [string] $RoleEntry.RoleName

    throw (
        "Die Rolle '$roleText' in '$TenantFqdn' ist aktiv und endet in $($Lifetime.Minutes) Minuten (erforderlich " +
        "sind mindestens $($script:MinimumRemainingMinutes)). Das Skript deaktiviert eine aktive Rolle nur mit " +
        '-RenewExpiringRole. Bitte die Rolle im Entra Admin Center (Privileged Identity Management, Meine Rollen, ' +
        'Aktive Zuweisungen) deaktivieren und das Skript erneut starten; es aktiviert die Rolle dann selbst. Oder ' +
        'das Skript mit -RenewExpiringRole starten: Dann deaktiviert und aktiviert es die Rolle selbst. Es wurde ' +
        'nichts deaktiviert; der Tenant wird nicht weiterverarbeitet.'
    )
}

function Get-PimFailureMessage {
    <#
    .SYNOPSIS
        Übersetzt typische PIM-Graph-Fehler (Richtlinienverstöße, fehlender Admin-Consent) in klare Hinweise.
    .DESCRIPTION
        -RoleEntry ist der aufgelöste Rolleneintrag (Resolve-GovernanceRole); ohne Eintrag sprechen die Hinweise
        allgemein von der Governance-Rolle. -DurationMinutes ist die angeforderte Aktivierungsdauer; ohne Angabe (0)
        nennen die Hinweise keine Dauer.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord,

        [AllowNull()]
        [object] $RoleEntry = $null,

        [int] $DurationMinutes = 0
    )

    $roleText = if ($null -ne $RoleEntry -and $RoleEntry.RoleName) { [string] $RoleEntry.RoleName } else { 'Governance-Rolle' }
    $text = (Get-GraphErrorText -ErrorRecord $ErrorRecord).Trim()
    $requested = if ($DurationMinutes -gt 0) { "Die angeforderte Dauer von $DurationMinutes Minuten" } else { 'Die angeforderte Dauer' }

    if ($text -match '(?i)ExpirationRule|maximum\s+allowed\s+duration|maximal\s+zulässige\s+Dauer') {
        $errorInfo = Get-GraphErrorInfo -Value $ErrorRecord -FallbackMessage $text
        return (
            "Die PIM-Aktivierung der Rolle '$roleText' wurde abgelehnt (ExpirationRule): $requested ist nach der " +
            'PIM-Richtlinie des Tenants nicht zulässig (Höchstdauer der Richtlinie oder Ende der Berechtigung). ' +
            "Meldung des Tenants: error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'. " +
            'Bitte -RoleActivationDurationMinutes verringern oder weglassen.'
        )
    }

    if ($text -match '(?i)MfaRule|AuthenticationContext|Multi-Factor|claims') {
        return (
            "Die PIM-Aktivierung der Rolle '$roleText' verlangt MFA oder einen Conditional-Access-" +
            'Authentifizierungskontext, der in dieser Anmeldesitzung nicht erfüllt ist. Bitte mit MFA anmelden ' +
            'oder die Rolle vorab im Entra Admin Center aktivieren.'
        )
    }

    if ($text -match '(?i)TicketingRule') {
        return (
            "Die PIM-Richtlinie verlangt für die Rolle '$roleText' Ticketangaben (TicketingRule). " +
            'Bitte -RoleActivationTicketNumber und -RoleActivationTicketSystem angeben.'
        )
    }

    if ($text -match '(?i)JustificationRule') {
        return (
            "Die PIM-Richtlinie verlangt für die Rolle '$roleText' eine Begründung (JustificationRule). " +
            'Bitte -RoleActivationJustification angeben.'
        )
    }

    if ($text -match '(?i)EligibilityRule|RoleEligibilityScheduleRequest|not\s+eligible|SubjectNotFound') {
        return (
            "Für das angemeldete Konto besteht keine gültige PIM-Berechtigung (eligible) für die Rolle " +
            "'$roleText'."
        )
    }

    if (Test-GraphForbidden -ErrorRecord $ErrorRecord) {
        $errorInfo = Get-GraphErrorInfo -Value $ErrorRecord -FallbackMessage $text
        return (
            "Microsoft Graph meldet HTTP 403 beim Prüfen oder Aktivieren der PIM-Rolle: " +
            "error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'. Mögliche Ursachen: " +
            'fehlende Administratoreinwilligung für RoleEligibilitySchedule.Read.Directory bzw. ' +
            'RoleAssignmentSchedule.ReadWrite.Directory, falscher Tenant oder noch nicht wirksame Aktivierung.'
        )
    }

    return $text
}

function Enable-GovernancePimRole {
    <#
    .SYNOPSIS
        Aktiviert eine berechtigte Entra-Rolle für das angemeldete Konto per PIM (POST v1.0 selfActivate).
    .DESCRIPTION
        Sendet einen unifiedRoleAssignmentScheduleRequest mit action = 'selfActivate' für den aufgelösten
        Rolleneintrag (-RoleEntry aus Resolve-GovernanceRole). Ohne -DurationMinutes enthält der Request keine eigene
        Dauer (kein scheduleInfo): Der Tenant legt sie fest, und das Ende der entstehenden aktiven Zuweisung zeigt sie.
        Mit -DurationMinutes enthält er scheduleInfo mit expiration AfterDuration. Lehnt der Tenant einen Request ohne
        Dauer mit HTTP 400 wegen der Dauer ab (ExpirationRule, scheduleInfo, expiration, duration), bricht die Funktion
        mit 'Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben' ab; sie rät keinen Wert
        und sendet nichts erneut. Lehnt der Tenant eine vorgegebene Dauer mit ExpirationRule ab, meldet Get-PimFailureMessage
        die Ablehnung samt Antwort des Tenants. Wurde die Rolle parallel bereits aktiviert (HTTP 400
        RoleAssignmentExists), wird dies als Erfolg behandelt. Wartet der Antrag auf eine Genehmigung
        (PendingApproval / PendingAdminDecision), bricht die Funktion mit einem klaren Hinweis ab. Weitere
        Richtlinienfehler (MfaRule, TicketingRule) übersetzt Get-PimFailureMessage. Das Skript liest die
        PIM-Richtlinie nie; Ablehnungen zeigen sich erst in der Antwort auf diesen Request.
    .PARAMETER DurationMinutes
        Optional (1 bis 1440). Ohne Angabe sendet die Funktion keine Dauer.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $PrincipalId,

        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [ValidateRange(1, 1440)]
        [int] $DurationMinutes,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Justification,

        [string] $TicketNumber = '',

        [string] $TicketSystem = ''
    )

    $roleText = [string] $RoleEntry.RoleName
    $roleDefinitionId = [string] $RoleEntry.RoleDefinitionId
    $hasDuration = $PSBoundParameters.ContainsKey('DurationMinutes')

    if ($PrincipalId -notmatch $script:GuidPattern) {
        throw "Ungültige Principal-ID für die PIM-Aktivierung: $PrincipalId"
    }

    if ($roleDefinitionId -notmatch $script:GuidPattern) {
        throw "Ungültige Rollendefinitions-ID für die PIM-Aktivierung: $roleDefinitionId"
    }

    $scope = if ([string]::IsNullOrWhiteSpace([string] $RoleEntry.DirectoryScopeId)) { '/' } else { [string] $RoleEntry.DirectoryScopeId }

    $body = [ordered]@{
        action           = 'selfActivate'
        principalId      = $PrincipalId
        roleDefinitionId = $roleDefinitionId
        directoryScopeId = $scope
        justification    = $Justification
    }

    if ($hasDuration) {
        $body['scheduleInfo'] = [ordered]@{
            startDateTime = [DateTime]::UtcNow.ToString('o')
            expiration    = [ordered]@{
                type     = 'AfterDuration'
                duration = [System.Xml.XmlConvert]::ToString([TimeSpan]::FromMinutes($DurationMinutes))
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($TicketNumber) -or -not [string]::IsNullOrWhiteSpace($TicketSystem)) {
        $body['ticketInfo'] = [ordered]@{
            ticketNumber = $TicketNumber
            ticketSystem = $TicketSystem
        }
    }

    try {
        $response = Invoke-Graph -Method POST -Uri $script:RoleAssignmentRequestsEndpoint -Body $body
    }
    catch {
        $errorText = Get-GraphErrorText -ErrorRecord $_

        if ($errorText -match '(?i)\bRoleAssignmentExists\b|role assignment already exists|Rollenzuweisung ist bereits vorhanden') {
            return [pscustomobject]@{
                RequestId     = ''
                Status        = 'Provisioned'
                AlreadyActive = $true
            }
        }

        if (-not $hasDuration -and (Get-GraphStatusCode -ErrorRecord $_) -eq 400 -and $errorText -match $script:DurationRefusalPattern) {
            $errorInfo = Get-GraphErrorInfo -Value $_ -FallbackMessage $errorText

            throw (
                'Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben. ' +
                "Die PIM-Aktivierung der Rolle '$roleText' wurde ohne eigene Dauer angefordert (kein scheduleInfo) und " +
                "mit HTTP 400 abgelehnt: error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'. Das " +
                'Skript rät keinen Wert und sendet den Request nicht erneut; die Rolle wurde nicht aktiviert.'
            )
        }

        $requestedMinutes = if ($hasDuration) { $DurationMinutes } else { 0 }
        $failure = Get-PimFailureMessage -ErrorRecord $_ -RoleEntry $RoleEntry -DurationMinutes $requestedMinutes
        throw $failure
    }

    $requestId = [string] (Get-SafeProperty -InputObject $response -Name 'id')
    $status = [string] (Get-SafeProperty -InputObject $response -Name 'status')

    if ($status -in @('PendingApproval', 'PendingAdminDecision')) {
        throw (
            "Die PIM-Aktivierung der Rolle '$roleText' erfordert eine Genehmigung und wartet auf Freigabe " +
            "(Status: $status, Request-ID: $requestId). Bitte nach der Genehmigung erneut starten."
        )
    }

    if ($status -in @('Denied', 'Failed', 'Canceled', 'Revoked')) {
        throw "Die PIM-Aktivierung der Rolle '$roleText' wurde nicht gewährt (Status: $status, Request-ID: $requestId)."
    }

    return [pscustomobject]@{
        RequestId     = $requestId
        Status        = $status
        AlreadyActive = $false
    }
}

function Wait-GovernanceRoleActivation {
    <#
    .SYNOPSIS
        Wartet nach selfActivate mit kurzem Backoff, bis die Rolle unter roleAssignmentScheduleInstances aktiv ist.
    .DESCRIPTION
        Liest die aktiven Zuweisungen, bis ein Eintrag mit der Rollen-ID des aufgelösten Rolleneintrags erscheint,
        und liefert dann alle aktiven Einträge dieser Rolle (für das späteste Ende). Das gilt auch für die Rolle zum
        Beenden einer Beziehung (Get-GovernanceRoleInstance -IncludeTerminationRole). Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [int] $TimeoutSeconds = 60
    )

    $roleText = [string] $RoleEntry.RoleName
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $delay = 2
    $attempt = 0

    while ($true) {
        $attempt++
        $active = @(
            Get-GovernanceRoleInstance -Kind Active -IncludeTerminationRole |
                Where-Object { $_.RoleDefinitionId -eq $RoleEntry.RoleDefinitionId }
        )

        if ($active.Count -gt 0) {
            return $active
        }

        $remaining = ($deadline - [DateTime]::UtcNow).TotalSeconds

        if ($remaining -le 0) {
            throw (
                "Zeitüberschreitung nach der PIM-Aktivierung: Die Rolle '$roleText' ist nach $TimeoutSeconds " +
                'Sekunden noch nicht als aktive Rollenzuweisung sichtbar.'
            )
        }

        $wait = [int] [Math]::Min($delay, [Math]::Ceiling($remaining))
        Write-Log -Message (
            "Warte auf die Bereitstellung der aktivierten PIM-Rolle '$roleText' (Versuch $attempt, " +
            "erneute Prüfung in $wait Sekunden)."
        )
        Start-Sleep -Seconds $wait
        $delay = [Math]::Min(15, $delay * 2)
    }
}

function Disable-GovernancePimRole {
    <#
    .SYNOPSIS
        Deaktiviert eine per PIM aktivierte Entra-Rolle für das angemeldete Konto (POST v1.0 selfDeactivate).
    .DESCRIPTION
        Sendet einen unifiedRoleAssignmentScheduleRequest mit action = 'selfDeactivate' für den aufgelösten
        Rolleneintrag (-RoleEntry). Das ist der erste Schritt der Erneuerung einer bald ablaufenden Rolle
        (Invoke-GovernanceRoleRenewal); selfExtend kommt nicht in Frage, weil das Verlängern einer aktivierten Rolle
        einen Administrator braucht. PIM erlaubt das Deaktivieren frühestens 5 Minuten nach dem Beginn der Aktivierung;
        Assert-RoleRenewable prüft das vorher. Lehnt PIM die Deaktivierung trotzdem ab, übersetzt die Funktion den Fehler.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $PrincipalId,

        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Justification
    )

    $roleText = [string] $RoleEntry.RoleName
    $roleDefinitionId = [string] $RoleEntry.RoleDefinitionId

    if ($PrincipalId -notmatch $script:GuidPattern) {
        throw "Ungültige Principal-ID für die PIM-Deaktivierung: $PrincipalId"
    }

    if ($roleDefinitionId -notmatch $script:GuidPattern) {
        throw "Ungültige Rollendefinitions-ID für die PIM-Deaktivierung: $roleDefinitionId"
    }

    $scope = if ([string]::IsNullOrWhiteSpace([string] $RoleEntry.DirectoryScopeId)) { '/' } else { [string] $RoleEntry.DirectoryScopeId }

    $body = [ordered]@{
        action           = 'selfDeactivate'
        principalId      = $PrincipalId
        roleDefinitionId = $roleDefinitionId
        directoryScopeId = $scope
        justification    = $Justification
    }

    try {
        $response = Invoke-Graph -Method POST -Uri $script:RoleAssignmentRequestsEndpoint -Body $body
    }
    catch {
        $errorText = Get-GraphErrorText -ErrorRecord $_

        if ($errorText -match '(?i)ActiveDurationTooShort|duration\s+is\s+too\s+short') {
            throw (
                "PIM hat die Deaktivierung der Rolle '$roleText' abgelehnt (ActiveDurationTooShort): PIM erlaubt das " +
                "Deaktivieren frühestens $($script:PimMinimumActivationAgeMinutes) Minuten nach der Aktivierung. Die " +
                'Rolle ist unverändert aktiv. Bitte kurz warten und das Skript erneut starten.'
            )
        }

        $failure = Get-PimFailureMessage -ErrorRecord $_ -RoleEntry $RoleEntry
        throw "Die PIM-Deaktivierung der Rolle '$roleText' ist fehlgeschlagen: $failure"
    }

    $requestId = [string] (Get-SafeProperty -InputObject $response -Name 'id')
    $status = [string] (Get-SafeProperty -InputObject $response -Name 'status')

    if ($status -in @('Denied', 'Failed', 'Canceled')) {
        throw "Die PIM-Deaktivierung der Rolle '$roleText' wurde nicht ausgeführt (Status: $status, Request-ID: $requestId)."
    }

    return [pscustomobject]@{
        RequestId = $requestId
        Status    = $status
    }
}

function Wait-GovernanceRoleDeactivation {
    <#
    .SYNOPSIS
        Wartet nach selfDeactivate mit kurzem Backoff, bis keine aktive Zuweisung der Rolle mehr sichtbar ist.
    .DESCRIPTION
        Liest die aktiven Zuweisungen, bis kein Eintrag mit der Rollen-ID des aufgelösten Rolleneintrags mehr
        erscheint. Erst danach darf die Rolle neu aktiviert werden; sonst träfe selfActivate auf die alte Zuweisung.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [int] $TimeoutSeconds = 60
    )

    $roleText = [string] $RoleEntry.RoleName
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $delay = 2
    $attempt = 0

    while ($true) {
        $attempt++
        $active = @(Get-GovernanceRoleInstance -Kind Active | Where-Object { $_.RoleDefinitionId -eq $RoleEntry.RoleDefinitionId })

        if ($active.Count -eq 0) {
            return
        }

        $remaining = ($deadline - [DateTime]::UtcNow).TotalSeconds

        if ($remaining -le 0) {
            throw (
                "Zeitüberschreitung nach der PIM-Deaktivierung: Die Rolle '$roleText' ist nach $TimeoutSeconds " +
                'Sekunden noch als aktive Rollenzuweisung sichtbar. Es wurde nicht neu aktiviert.'
            )
        }

        $wait = [int] [Math]::Min($delay, [Math]::Ceiling($remaining))
        Write-Log -Message (
            "Warte auf die Deaktivierung der PIM-Rolle '$roleText' (Versuch $attempt, " +
            "erneute Prüfung in $wait Sekunden)."
        )
        Start-Sleep -Seconds $wait
        $delay = [Math]::Min(15, $delay * 2)
    }
}

function Resolve-ActivationDuration {
    <#
    .SYNOPSIS
        Bestimmt die Aktivierungsdauer, die das Skript sendet: die Vorgabe des Operators oder keine.
    .DESCRIPTION
        Das Skript hat keine feste Standarddauer und liest die PIM-Richtlinie nie. Ohne -OperatorMinutes
        (-RoleActivationDurationMinutes) sendet selfActivate keine eigene Dauer (Minutes ist $null): Der Tenant legt sie
        fest, und das Ende der entstehenden aktiven Zuweisung ergibt die Restlaufzeit. Mit -OperatorMinutes ist das genau
        die gesendete Dauer; ob der Tenant sie zulässt (ExpirationRule), zeigt erst die Antwort auf selfActivate. Je
        Tenant müssen nach Anmeldung und Rolle mindestens 15 Minuten Laufzeit bleiben; eine Vorgabe von höchstens
        15 Minuten stoppt deshalb, bevor etwas aktiviert oder deaktiviert wird (die Anmeldung braucht Zeit, die Prüfung
        nach der Aktivierung bestünde nie). Das Log nennt die Dauer und ihre Quelle.
    .OUTPUTS
        PSCustomObject mit Minutes (die gesendete Dauer oder $null) und Source (Operator oder Tenant).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [Nullable[int]] $OperatorMinutes = $null
    )

    if ($null -eq $OperatorMinutes) {
        # Die Dauer steht auch in der Zeile, die das Aktivieren ankündigt; auf der Konsole nur mit -Diagnostic.
        Write-Log -Detail -Message 'Aktivierungsdauer: keine Vorgabe; der Tenant legt sie fest (die aktive Zuweisung nennt das Ende)'

        return [pscustomobject]@{
            Minutes = $null
            Source  = 'Tenant'
        }
    }

    $minutes = [int] $OperatorMinutes
    $roleText = [string] $RoleEntry.RoleName
    Write-Log -Detail -Message "Aktivierungsdauer: $minutes Minuten (Vorgabe des Operators)"

    if ($minutes -le $script:MinimumRemainingMinutes) {
        throw (
            "Die vorgegebene Aktivierungsdauer von $minutes Minuten (-RoleActivationDurationMinutes) genügt nicht: Je " +
            "Tenant müssen nach Anmeldung und Rolle mindestens $($script:MinimumRemainingMinutes) Minuten Laufzeit " +
            "bleiben, die Dauer muss also länger als $($script:MinimumRemainingMinutes) Minuten sein (die Anmeldung " +
            "braucht Zeit). Die Rolle '$roleText' in '$TenantFqdn' wurde weder aktiviert noch deaktiviert. Bitte " +
            '-RoleActivationDurationMinutes erhöhen oder weglassen.'
        )
    }

    return [pscustomobject]@{
        Minutes = $minutes
        Source  = 'Operator'
    }
}

function Invoke-GovernanceRoleRenewal {
    <#
    .SYNOPSIS
        Erneuert eine bald ablaufende, per PIM aktivierte Rolle: deaktivieren, auf das Ende warten, neu aktivieren.
    .DESCRIPTION
        selfDeactivate (Disable-GovernancePimRole), Warten, bis keine aktive Zuweisung der Rolle mehr sichtbar ist
        (Wait-GovernanceRoleDeactivation), dann selfActivate mit Begründung und Ticketangaben (Enable-GovernancePimRole;
        ExpirationRule, MfaRule, TicketingRule und PendingApproval behandelt dieselbe Funktion wie bei jeder Aktivierung)
        und Warten auf die neue aktive Zuweisung (Wait-GovernanceRoleActivation). Ohne -DurationMinutes sendet selfActivate
        keine eigene Dauer; verlangt der Tenant eine, scheitert die Neuaktivierung erst nach dem Deaktivieren.
        selfExtend wird nicht verwendet: Das Verlängern einer aktivierten Rolle braucht einen Administrator. Gelingt
        selfDeactivate und scheitert die Neuaktivierung, bricht die Funktion mit 'Rolle deaktiviert, Neuaktivierung
        fehlgeschlagen' ab; die Rolle ist dann nicht mehr aktiv. Die Voraussetzungen (Assert-RoleRenewable und
        Assert-RenewalRequested) stehen vorher fest. Aufruf immer mit @(...).
    .PARAMETER DurationMinutes
        Optional (1 bis 1440): die Vorgabe des Operators für die Neuaktivierung. Ohne Angabe sendet die Funktion keine Dauer.
    .OUTPUTS
        Alle aktiven Einträge der neu aktivierten Rolle.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $PrincipalId,

        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [Parameter(Mandatory)]
        [string] $TenantFqdn,

        [ValidateRange(1, 1440)]
        [int] $DurationMinutes,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Justification,

        [string] $TicketNumber = '',

        [string] $TicketSystem = '',

        [int] $TimeoutSeconds = 60
    )

    $roleText = [string] $RoleEntry.RoleName
    $hasDuration = $PSBoundParameters.ContainsKey('DurationMinutes')
    $durationText = if ($hasDuration) { "für $DurationMinutes Minuten" } else { 'ohne eigene Dauer (der Tenant legt sie fest)' }

    Write-Log -Symbol Action -Message "Deaktiviere die Rolle '$roleText' in $TenantFqdn über PIM (selfDeactivate); danach folgt die Neuaktivierung."
    $null = Disable-GovernancePimRole -PrincipalId $PrincipalId -RoleEntry $RoleEntry -Justification $Justification
    Wait-GovernanceRoleDeactivation -RoleEntry $RoleEntry -TimeoutSeconds $TimeoutSeconds
    Write-Log -Symbol Action -Message "Die Rolle '$roleText' ist in $TenantFqdn deaktiviert. Aktiviere sie über PIM $durationText..."

    $enableParameters = @{
        PrincipalId   = $PrincipalId
        RoleEntry     = $RoleEntry
        Justification = $Justification
        TicketNumber  = $TicketNumber
        TicketSystem  = $TicketSystem
    }

    if ($hasDuration) {
        $enableParameters.DurationMinutes = $DurationMinutes
    }

    try {
        $null = Enable-GovernancePimRole @enableParameters
    }
    catch {
        $detail = ([string] $_.Exception.Message).Trim().TrimEnd('.')

        throw (
            "Rolle deaktiviert, Neuaktivierung fehlgeschlagen: Die Rolle '$roleText' in '$TenantFqdn' wurde " +
            "deaktiviert, die erneute Aktivierung scheiterte aber: $detail. Die Rolle ist jetzt nicht mehr aktiv und " +
            'muss neu aktiviert werden (neuer Lauf, sofern sie berechtigt ist, oder im Entra Admin Center). Der ' +
            'Tenant wird nicht weiterverarbeitet.'
        )
    }

    return @(Wait-GovernanceRoleActivation -RoleEntry $RoleEntry -TimeoutSeconds $TimeoutSeconds)
}

# ---------------------------------------------------------------------------
# Rolle, Token und Laufzeit je Tenant
# ---------------------------------------------------------------------------

function Test-GovernanceAccess {
    <#
    .SYNOPSIS
        Liest einmal die Tenant-Governance-API des Tenants und meldet den HTTP-Status, ohne selbst abzubrechen.
    .DESCRIPTION
        Master: GET /directory/tenantGovernance/settings. Member: GET governanceInvitations, gefiltert auf den
        eigenen Tenant. Jeder HTTP-403 zählt für den Schutzschalter der Engine als Fehler; Initialize-GovernanceRole
        liest deshalb genau einmal vor einer Aktivierung (bei einer Erneuerung entfällt diese Leseprobe) und, wenn das
        Token ersetzt wurde, einmal danach. Der Aufruf erfolgt innerhalb der Governance-Sitzung des Tenants.
    .OUTPUTS
        PSCustomObject mit Success, StatusCode (0 ohne HTTP-Antwort) und Message.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    Assert-ActiveSession -Session $Session

    if ($Session.Kind -eq 'Master') {
        $uri = $script:SettingsEndpoint
        $forbiddenMessage = $script:MasterForbiddenMessage
    }
    else {
        $filter = "governedTenantId eq '$($Session.TenantId)'"
        $uri = '{0}?$filter={1}' -f $script:InvitationsEndpoint, [uri]::EscapeDataString($filter)
        $forbiddenMessage = $script:MemberForbiddenMessage
    }

    try {
        $null = Invoke-Graph -Method GET -Uri $uri
    }
    catch {
        return [pscustomobject]@{
            Success    = $false
            StatusCode = Get-GraphStatusCode -ErrorRecord $_
            Message    = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $forbiddenMessage
        }
    }

    return [pscustomobject]@{
        Success    = $true
        StatusCode = 200
        Message    = ''
    }
}

function Update-GovernanceSessionToken {
    <#
    .SYNOPSIS
        Meldet ein zweites Mal an (neuer MSAL-Client), damit das Token die Rolle im Claim wids enthält.
    .DESCRIPTION
        Rollen stehen im Claim wids und werden nur bei der Ausstellung eines Tokens übernommen. Das Token, das die
        Engine hält, enthält eine danach aktivierte Rolle deshalb nicht. Die zweite interaktive Anmeldung läuft über
        einen neuen MSAL-Client mit leerem Cache, der das alte Token nicht zurückgeben kann. Danach gelten dieselben
        Prüfungen wie nach jeder Anmeldung (Tenant, delegiertes Token, alle Scopes), und es muss dasselbe Konto wie
        bei der ersten Anmeldung sein; ein anderes Konto stoppt den Tenant. Fehlt die Rolle auch im neuen Token im
        Claim wids, stoppt der Tenant ebenfalls. Erst nach allen Prüfungen übernimmt die Engine das neue Token.
        Mit -AfterRenewal läuft dieselbe Anmeldung nach der Erneuerung einer Rolle: Das gehaltene Token stammt dann
        aus der alten Aktivierung und enthält die Rolle womöglich noch, gilt aber nicht für die neue Laufzeit.
        Mit -AdditionalRoleEntry (die Rolle zum Beenden einer Beziehung) trägt dasselbe neue Token auch diese Rollen: Es
        bleibt bei einer zweiten Anmeldung. Fehlt eine solche Rolle im neuen Token, stoppt der Tenant nicht; die Funktion
        meldet sie in MissingAdditional, damit nur das Beenden entfällt.
    .PARAMETER RenewedRoleName
        Optional mit -AfterRenewal: der Name der erneuerten Rolle, wenn es nicht die Rolle aus -RoleEntry ist (die Rolle
        zum Beenden einer Beziehung). Ohne Angabe nennt die Meldung die Rolle aus -RoleEntry.
    .OUTPUTS
        PSCustomObject mit MissingAdditional (die Einträge aus -AdditionalRoleEntry, deren Rolle im neuen Token fehlt).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [object[]] $AdditionalRoleEntry = @(),

        [switch] $AfterRenewal,

        [string] $RenewedRoleName = ''
    )

    $fqdn = $Session.TenantFqdn
    $roleText = [string] $RoleEntry.RoleName
    $renewedText = if ($RenewedRoleName) { $RenewedRoleName } else { $roleText }
    $additional = @($AdditionalRoleEntry | Where-Object { $null -ne $_ })
    $result = $null
    $failure = $null
    $Session.SignInCount++
    $script:SignInTotals[[string] $Session.Kind]++

    $reasonText = if ($AfterRenewal) {
        "Die Rolle '$renewedText' in '$fqdn' wurde erneuert; das gehaltene Token stammt aus der alten Aktivierung."
    }
    else {
        $heldWids = @(Get-SafeArray -InputObject $Session.Claims -Name 'Wids')
        $missingNames = @(
            foreach ($required in (@($RoleEntry) + $additional)) {
                if ($heldWids -notcontains [string] $required.RoleDefinitionId) {
                    [string] $required.RoleName
                }
            }
        )

        if ($missingNames.Count -eq 0) {
            $missingNames = @($roleText)
        }

        $missingText = (@($missingNames | ForEach-Object { "'$_'" }) -join ', ')
        $roleNoun = if ($missingNames.Count -gt 1) { 'die Rollen' } else { 'die Rolle' }
        "Das gehaltene Token für '$fqdn' enthält $roleNoun $missingText nicht (Claim wids)."
    }
    # Die ausführliche Zeile steht in der Logdatei; auf der Konsole zeigt die hervorgehobene Zeile, was zu tun ist.
    Write-Log -Detail -Message (
        "$reasonText Zweite Anmeldung: Bitte im Browser mit demselben Konto '$($Session.Account)' anmelden und die " +
        'Anmeldung vollständig abschließen.'
    )
    $noticeReason = if ($AfterRenewal) {
        'Die Rolle wurde erneuert; das gehaltene Token stammt aus der alten Aktivierung.'
    }
    else {
        'Das gehaltene Token enthält die Rolle noch nicht (Claim wids).'
    }
    Write-SignInNotice -Session $Session -Second -Reason $noticeReason

    try {
        $result = Request-EngineToken -Engine $Session.Engine -TenantId $Session.TenantId -NewClient
    }
    catch {
        $failure = $_
    }

    if ($null -eq $result) {
        Write-Log -Level WARN -Message "Sign-in did not complete for $fqdn"
        $detail = if ($null -ne $failure) {
            "Ursprünglicher Fehler: $(Protect-SensitiveText -Value $failure.Exception.Message)"
        }
        else {
            'Die Engine hat kein Token zurückgegeben.'
        }

        throw (
            "Die zweite Anmeldung am Tenant '$fqdn' ($($Session.TenantId)) wurde nicht abgeschlossen; es wurde kein " +
            "Token ausgestellt. Der Tenant wird nicht weiterverarbeitet. $detail"
        )
    }

    $claims = $result.Claims
    $accountText = if ([string]::IsNullOrWhiteSpace($claims.Account)) { '(account unavailable)' } else { $claims.Account }
    $tenantText = if ([string]::IsNullOrWhiteSpace($claims.TenantId)) { '(tenant unavailable)' } else { $claims.TenantId }
    Write-Log -Detail -Message "Signed in as $accountText in $tenantText"

    $identityParameters = @{
        Claims            = $claims
        ExpectedTenantId  = $Session.TenantId
        TenantFqdn        = $fqdn
        RequiredScopes    = $Session.RequiredScopes
        ForbiddenTenantId = $Session.ForbiddenTenantId
        ExpectedAccount   = $Session.Account
    }
    Assert-TokenIdentity @identityParameters

    if ($claims.Wids -notcontains $RoleEntry.RoleDefinitionId) {
        throw (
            "Die Rolle '$roleText' fehlt auch nach der zweiten Anmeldung im Claim wids des Tokens für '$fqdn'. Der " +
            'Tenant wird nicht weiterverarbeitet (Failed). Mögliche Ursachen: Die Aktivierung ist noch nicht ' +
            'wirksam, oder die Zuweisung wirkt nicht im Token.'
        )
    }

    $entryTenantId = [string] (Get-SafeProperty -InputObject $result.Entry -Name 'TenantId')
    $storeKey = if ([string]::IsNullOrWhiteSpace($entryTenantId)) { $Session.TenantId } else { $entryTenantId }
    $Session.Engine.SetTokenForTenantAndScope($storeKey, $script:GraphDefaultScope, $result.Entry)
    $Session.Claims = $claims

    # Die ausführlichen Zeilen zum neuen Token stehen in der Logdatei; die Zeile mit dem Konto zeigt dasselbe auf der Konsole.
    Write-Log -Detail -Message "Das neue Token für '$fqdn' enthält die Rolle '$roleText' (Claim wids)."
    Write-Log -Symbol Done -Message "Angemeldet $accountText $($script:ConsoleDot) Tenant geprüft $($script:ConsoleDot) Rolle '$roleText' im Token"

    $missingAdditional = [System.Collections.Generic.List[object]]::new()

    foreach ($extra in $additional) {
        if ($claims.Wids -contains [string] $extra.RoleDefinitionId) {
            Write-Log -Detail -Message "Das neue Token für '$fqdn' enthält auch die Rolle zum Beenden '$($extra.RoleName)' (Claim wids)."
        }
        else {
            $missingAdditional.Add($extra)
            Write-Log -Level WARN -Message (
                "Die Rolle zum Beenden '$($extra.RoleName)' fehlt auch nach der zweiten Anmeldung im Claim wids des " +
                "Tokens für '$fqdn'. Beziehungen werden in diesem Tenant nicht beendet."
            )
        }
    }

    return [pscustomobject]@{
        MissingAdditional = $missingAdditional.ToArray()
    }
}

function Assert-SessionLifetime {
    <#
    .SYNOPSIS
        Stoppt mit einer klaren Meldung, wenn Token oder Rolle weniger als 15 Minuten gültig bleiben.
    .DESCRIPTION
        Tokens werden nicht erneuert. Maßgeblich ist der frühere von zwei Zeitpunkten: der Ablauf des Tokens (Claim
        exp, nicht exp minus iat) und das Ende der aktiven Rolle (RoleEndUtc der Sitzung: das späteste Ende unter
        allen aktiven Zuweisungen der gewählten Rolle; $null bedeutet unbefristet). Eine Rolle über Delegation
        (RoleDelegated) hat kein Ende, das das Skript kennt: Dort zählt allein das Token. Mit -IncludeTerminationRole
        begrenzt auch das Ende der Rolle zum Beenden einer Beziehung (TerminationRoleEndUtc) die Laufzeit.
    .OUTPUTS
        PSCustomObject mit RemainingMinutes, LimitedBy (Token oder Rolle) und LimitUtc.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [int] $MinimumMinutes = $script:MinimumRemainingMinutes,

        [switch] $IncludeTerminationRole
    )

    $fqdn = $Session.TenantFqdn
    $expires = if ($null -ne $Session.Claims) { $Session.Claims.Expires } else { $null }

    if ($null -eq $expires) {
        throw (
            "Die Gültigkeit des Tokens für den $($Session.Kind) '$fqdn' ist nicht lesbar (Claim exp fehlt). Der " +
            'Tenant wird nicht weiterverarbeitet.'
        )
    }

    $tokenEnd = ([DateTime] $expires).ToUniversalTime()
    $limit = $tokenEnd
    $limitedBy = 'Token'
    $roleEnd = $Session.RoleEndUtc

    if ($IncludeTerminationRole) {
        $terminationEnd = Get-SafeProperty -InputObject $Session -Name 'TerminationRoleEndUtc'

        if ($null -ne $terminationEnd -and ($null -eq $roleEnd -or ([DateTime] $terminationEnd) -lt ([DateTime] $roleEnd))) {
            $roleEnd = $terminationEnd
        }
    }

    if ($null -ne $roleEnd -and ([DateTime] $roleEnd).ToUniversalTime() -lt $limit) {
        $limit = ([DateTime] $roleEnd).ToUniversalTime()
        $limitedBy = 'Rolle'
    }

    $remaining = $limit - [DateTime]::UtcNow
    $minutes = [Math]::Max(0, [int] [Math]::Floor($remaining.TotalMinutes))

    if ($remaining.TotalMinutes -lt $MinimumMinutes) {
        $roleClause = if ([bool] (Get-SafeProperty -InputObject $Session -Name 'RoleDelegated' -Default $false)) {
            'Rolle über Delegation im Token (ohne eigenes Ende)'
        }
        elseif ($null -eq $roleEnd) {
            'Rolle aktiv bis unbefristet'
        }
        else {
            "Rolle aktiv bis $(Format-UtcAndLocalTime -Utc $roleEnd)"
        }

        throw (
            "Die Restlaufzeit für den $($Session.Kind) '$fqdn' beträgt nur $minutes Minuten; erforderlich sind " +
            "mindestens $MinimumMinutes. Begrenzt wird sie durch: $limitedBy. Token gültig bis " +
            "$(Format-UtcAndLocalTime -Utc $tokenEnd), $roleClause. Tokens werden nicht erneuert; der " +
            'Tenant wird nicht weiterverarbeitet.'
        )
    }

    return [pscustomobject]@{
        RemainingMinutes = $minutes
        LimitedBy        = $limitedBy
        LimitUtc         = $limit
    }
}

function Get-RemainingTimeText {
    <#
    .SYNOPSIS
        Formatiert die Restlaufzeit für die Konsole: "Restlaufzeit N min (begrenzt durch: Rolle|Token)".
    .PARAMETER Lifetime
        Das Ergebnis von Assert-SessionLifetime.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Lifetime
    )

    return "Restlaufzeit $($Lifetime.RemainingMinutes) min (begrenzt durch: $($Lifetime.LimitedBy))"
}

function Write-TokenRoleLog {
    <#
    .SYNOPSIS
        Protokolliert die Rollen-IDs im Claim wids des gehaltenen Tokens und die IDs, die die Master-Sitzung kennt.
    .DESCRIPTION
        Der Eintrag zeigt, ob ein Konto aus dem Master die Rolle im Token trägt und ob die Master-Sitzung die ID der
        Rolle ermitteln konnte (PIM-Zuweisungen, Beziehungen, Templates). Rollen-IDs sind keine Geheimnisse; der
        Tokenwert kommt nie ins Log. Mit -RoleOrder nennt der Eintrag die IDs der angegebenen Rollen (Standard: die
        beiden Governance-Rollen; zum Beenden einer Beziehung alle drei Rollen).
    .PARAMETER Detail
        Detailzeile: Sie steht in der Logdatei, auf der Konsole nur mit -Diagnostic. Der Aufrufer setzt sie, wenn die Rolle im
        Token steht; fehlt sie, bleibt die Zeile sichtbar.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [string[]] $RoleOrder = $script:GovernanceRoleNames,

        [switch] $Detail
    )

    $wids = @(Get-SafeArray -InputObject $Session.Claims -Name 'Wids')
    $widsText = if ($wids.Count -gt 0) { $wids -join ', ' } else { 'keine' }
    $known = @(
        foreach ($governanceRoleName in $RoleOrder) {
            $knownId = [string] $script:GovernanceRoleIds[$governanceRoleName]
            $shownId = if ($knownId) { $knownId } else { 'nicht aus der Master-Sitzung ermittelt' }
            "$governanceRoleName = $shownId"
        }
    )

    Write-Log -Detail:$Detail -Message (
        "Rollen-IDs im Token (Claim wids) von '$($Session.Account)' in '$($Session.TenantFqdn)': $widsText. " +
        "Gesuchte Rollen laut Master-Sitzung: $($known -join '; ')."
    )
}

function Write-RoleFallbackWarning {
    <#
    .SYNOPSIS
        Gibt die Warnung zum Rückfall auf Global Administrator höchstens einmal je Rolle und Tenant aus.
    .DESCRIPTION
        Dient dieselbe Rückfall-Rolle in einem Tenant mehreren Zwecken (etwa als Rolle des Members und später in der Phase
        BEENDEN zum Beenden von Beziehungen), erscheint die Warnung nur beim ersten Mal. Gemerkt wird die Rolle auf der
        Sitzung (FallbackWarnedRoles, eine HashSet[string]); jeder Tenant hat in einem Lauf genau eine Sitzung.
        Die Menge wird direkt aus der Eigenschaft gelesen, nicht über Get-SafeProperty: Ein Rückgabewert einer Funktion
        wird aufgerollt, eine Menge mit einer Rolle käme als [string] zurück, und .Add() schlüge fehl.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $RoleDisplayName,

        [Parameter(Mandatory)]
        [string] $Message
    )

    $stored = $null
    $isDictionary = ($Session -is [System.Collections.IDictionary])

    if ($isDictionary) {
        if ($Session.Contains('FallbackWarnedRoles')) {
            $stored = $Session['FallbackWarnedRoles']
        }
    }
    elseif ($null -ne $Session.PSObject.Properties['FallbackWarnedRoles']) {
        $stored = $Session.PSObject.Properties['FallbackWarnedRoles'].Value
    }

    if ($stored -is [System.Collections.Generic.HashSet[string]]) {
        $warnedSet = $stored
    }
    else {
        # Fehlt die Menge oder hat sie eine andere Form (Text, Array), entsteht eine neue; gemerkte Rollen bleiben erhalten.
        $warnedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

        foreach ($warnedRole in @($stored)) {
            if (-not [string]::IsNullOrWhiteSpace([string] $warnedRole)) {
                [void] $warnedSet.Add([string] $warnedRole)
            }
        }

        if ($isDictionary) {
            $Session['FallbackWarnedRoles'] = $warnedSet
        }
        else {
            Set-PlanValue -Plan $Session -Name 'FallbackWarnedRoles' -Value $warnedSet
        }
    }

    if (-not $warnedSet.Add($RoleDisplayName)) {
        return
    }

    Write-Log -Level WARN -Message $Message
}

function Initialize-DelegatedRole {
    <#
    .SYNOPSIS
        Übernimmt die Rolle eines delegierten Kontos aus dem Token: keine PIM-Abfrage, keine Aktivierung, keine zweite Anmeldung.
    .DESCRIPTION
        Ein Master-Konto (Delegation, GDAP) hat im Member kein Benutzerobjekt: /me und die PIM-Abfragen scheitern, und
        es gibt nichts zu aktivieren. Seine Rolle kommt über eine Gruppe des Masters, die der Snapshot der Beziehung
        im Member nennt, und steht im Claim wids des Tokens. Die Funktion setzt die gefundene Rolle (Resolve-DelegatedRole)
        in die Sitzung (RoleActivated bleibt $false, RoleDelegated ist $true, RoleEndUtc bleibt leer, weil das Skript kein
        Ende der Rolle kennt), warnt einmal je Rolle und Tenant bei 'Global Administrator' und prüft die Restlaufzeit allein
        am Token (mindestens 15 Minuten, begrenzt durch: Token). Danach folgt wie bei jeder Rolle genau ein Lesezugriff auf
        die Tenant-Governance-API, der HTTP 200 liefern muss. Es folgen weder /me noch PIM-Aufrufe noch eine zweite
        Anmeldung.
    .PARAMETER Role
        Ergebnis von Resolve-DelegatedRole mit Decision Delegated.
    .PARAMETER Detected
        Token: Das Konto stammt laut Claim idp aus dem Master-Tenant (Test-MasterAccount). Refusal: Graph hat die
        PIM-Abfrage mit HTTP 400 abgelehnt, weil das Konto im Tenant kein Benutzerobjekt hat.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Role,

        [Parameter(Mandatory)]
        [ValidateSet('Token', 'Refusal')]
        [string] $Detected
    )

    Assert-ActiveSession -Session $Session

    $fqdn = $Session.TenantFqdn
    $roleText = [string] $Role.RoleName
    $account = [string] $Session.Account

    $Session.RoleName = $roleText
    $Session.RoleDefinitionId = [string] $Role.RoleDefinitionId
    $Session.RoleActivated = $false
    $Session.RoleDelegated = $true
    $Session.RoleEndUtc = $null
    $Session.ForbiddenRetryRemaining = 0

    # Die ausführlichen Zeilen stehen in der Logdatei; auf der Konsole zeigt die Zeile mit der Rolle und der Restlaufzeit unten dasselbe.
    if ($Detected -eq 'Token') {
        $homeTenantId = [string] (Get-SafeProperty -InputObject $Session.Claims -Name 'HomeTenantId')

        Write-Log -Detail -Message (
            "Das Konto '$account' stammt aus dem Master-Tenant $homeTenantId (Claim idp) und meldet sich in '$fqdn' " +
            "per Delegation an. Das Token enthält die Rolle '$roleText' (Claim wids): PIM wird nicht abgefragt, nichts " +
            'aktiviert, und es folgt keine zweite Anmeldung.'
        )
    }
    else {
        Write-Log -Detail -Message (
            "Graph lehnt die PIM-Abfrage in '$fqdn' mit HTTP 400 ab: Das Konto '$account' hat dort kein " +
            "Benutzerobjekt (delegierter Administrator). Das Token enthält die Rolle '$roleText' (Claim wids); sie " +
            'gilt über Delegation, ohne Aktivierung und ohne zweite Anmeldung.'
        )
    }

    Write-TokenRoleLog -Session $Session -Detail

    if ($Role.IsFallback) {
        Write-RoleFallbackWarning -Session $Session -RoleDisplayName $roleText -Message (
            "Rückfall auf '$roleText' in '$fqdn': Das Token enthält '$($script:PrimaryGovernanceRoleName)' nicht " +
            "(Claim wids), aber '$roleText'. Die Rolle gilt über Delegation; sie ist weitreichender als für den " +
            'Handshake nötig.'
        )
    }

    $lifetime = Assert-SessionLifetime -Session $Session
    $access = Test-GovernanceAccess -Session $Session

    if (-not $access.Success) {
        throw (
            "Der Governance-Lesezugriff in '$fqdn' ist mit der Rolle '$roleText' aus dem Token (Delegation) " +
            "fehlgeschlagen: $($access.Message)"
        )
    }

    Write-Log -Detail -Message "Governance-Lesezugriff in '$fqdn': HTTP 200."
    $Session.RoleReady = $true
    # Die ausführliche Zeile steht in der Logdatei; auf der Konsole zeigt die kurze Zeile dasselbe.
    Write-Log -Detail -Message (
        "Rolle über Delegation im Token, Restlaufzeit $($lifetime.RemainingMinutes) Minuten " +
        "(begrenzt durch: $($lifetime.LimitedBy))"
    )
    Write-Log -Symbol Done -Message "Rolle '$roleText' (Delegation): $(Get-RemainingTimeText -Lifetime $lifetime)"
}

function Initialize-DelegatedTerminationRole {
    <#
    .SYNOPSIS
        Übernimmt die Rolle zum Beenden einer Beziehung aus dem Token eines delegierten Kontos: keine PIM-Abfrage, keine Aktivierung.
    .DESCRIPTION
        Wird in der Phase BEENDEN von Resolve-TerminationPrerequisite aufgerufen, wenn die Sitzung über Delegation
        (RoleDelegated) läuft. Das Beenden braucht im Member 'Tenant Governance Relationship Administrator'; ersatzweise
        gilt 'Global Administrator', mit höchstens einer Rückfall-Warnung je Rolle und Tenant. 'Tenant Governance
        Administrator' genügt nicht. Die Funktion liest allein den Claim wids des gehaltenen Tokens (Resolve-DelegatedRole
        in der Reihenfolge der Rollen zum Beenden, mit den IDs der Master-Sitzung) und ruft weder PIM noch Graph auf; es
        folgt auch keine zweite Anmeldung. Fehlt der optionale Scope (-ScopePresent $false), prüft sie nur das Token und
        setzt nichts auf bereit. Fehlt die Rolle im Token, liefert sie die Beschreibung des Fehlenden zurück, ohne selbst
        eine Warnung auszugeben (der Aufrufer gibt genau eine gesammelte Meldung aus). Enthält wids beide Rollen, gilt
        'Tenant Governance Relationship Administrator' (feste Reihenfolge, keine Rückfall-Warnung). Kennt die
        Master-Sitzung die Rollen-ID von 'Tenant Governance Relationship Administrator' nicht (kein Template, kein
        Snapshot einer Beziehung und keine PIM-Zuweisung des Master-Kontos nennt sie), lässt sich diese Rolle im Token
        nicht erkennen: Die Funktion meldet das mit einer eigenen WARNING und prüft den Rückfall auf 'Global
        Administrator'.
    .OUTPUTS
        PSCustomObject mit Ready (bool) und MissingRole (Text oder leer).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [bool] $ScopePresent = $true
    )

    $fqdn = $Session.TenantFqdn
    $account = [string] $Session.Account
    $role = Resolve-DelegatedRole -Claims $Session.Claims -RoleOrder $script:TerminationRoleNames
    $primaryIdKnown = -not [string]::IsNullOrWhiteSpace([string] $script:GovernanceRoleIds[$script:TerminationRoleName])
    $unknownIdText = (
        "Die Rollen-ID von '$($script:TerminationRoleName)' ist aus den Abfragen der Master-Sitzung nicht bekannt " +
        '(kein Template, kein Snapshot einer Beziehung und keine PIM-Zuweisung des Master-Kontos nennt die Rolle); ob ' +
        'das Token sie enthält (Claim wids), lässt sich daher nicht prüfen'
    )

    if ($role.Decision -ne 'Delegated') {
        $missingText = (
            "Rolle '$($script:TerminationRoleName)' (ersatzweise '$($script:FallbackGovernanceRoleName)'; " +
            "'$($script:PrimaryGovernanceRoleName)' genügt nicht) im Token (Claim wids)"
        )

        if (-not $primaryIdKnown) {
            $missingText = "$missingText; $unknownIdText"
        }

        $Session.TerminationRoleProblem = $missingText

        return [pscustomobject]@{ Ready = $false; MissingRole = $missingText }
    }

    if (-not $ScopePresent) {
        if (-not $primaryIdKnown) {
            Write-Log -Detail -Message "${fqdn}: $unknownIdText. Zum Beenden käme ersatzweise '$($role.RoleName)' aus dem Token in Frage."
        }

        return [pscustomobject]@{ Ready = $false; MissingRole = '' }
    }

    $Session.TerminationRoleName = [string] $role.RoleName
    $Session.TerminationRoleDefinitionId = [string] $role.RoleDefinitionId
    $Session.TerminationRoleActivated = $false
    $Session.TerminationRoleDelegated = $true
    $Session.TerminationRoleEndUtc = $null
    $Session.TerminationRoleProblem = ''
    $Session.TerminationRoleReady = $true

    if (-not $primaryIdKnown) {
        # Eigene Meldung, nicht über die Rückfall-Warnung: Diese erscheint je Rolle und Tenant nur einmal und könnte
        # schon für die Rolle des Members ausgegeben worden sein.
        Write-Log -Level WARN -Message "${fqdn}: $unknownIdText. Zum Beenden wird ersatzweise '$($role.RoleName)' aus dem Token verwendet."
    }

    Write-Log -Detail -Message (
        "Rolle zum Beenden über Delegation im Token: '$($role.RoleName)' (Claim wids) für das Konto '$account' in " +
        "'$fqdn'. Es folgen keine PIM-Abfrage, keine Aktivierung und keine zweite Anmeldung."
    )

    if ($role.IsFallback) {
        $reasonText = if ($primaryIdKnown) {
            "Das Token enthält '$($script:TerminationRoleName)' nicht (Claim wids), aber '$($role.RoleName)'."
        }
        else {
            "Die Rollen-ID von '$($script:TerminationRoleName)' ist nicht bekannt; das Token enthält '$($role.RoleName)' (Claim wids)."
        }

        Write-RoleFallbackWarning -Session $Session -RoleDisplayName ([string] $role.RoleName) -Message (
            "Rückfall auf '$($role.RoleName)' zum Beenden in '$fqdn': $reasonText Die Rolle gilt über " +
            'Delegation; sie ist weitreichender als zum Beenden einer Beziehung nötig.'
        )
    }

    return [pscustomobject]@{ Ready = $true; MissingRole = '' }
}

function Get-RoleUsedText {
    <#
    .SYNOPSIS
        Liefert die Rolle für das Ergebnis eines Members; eine Rolle über Delegation trägt den Zusatz " (Delegation)".
    .DESCRIPTION
        Wurde für das Beenden von Beziehungen eine Rolle vorbereitet, folgt "; Beenden: <Rolle>" (bei einer Rolle über
        Delegation ebenfalls mit " (Delegation)").
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $roleText = [string] (Get-SafeProperty -InputObject $Session -Name 'RoleName')

    if ($roleText -and [bool] (Get-SafeProperty -InputObject $Session -Name 'RoleDelegated' -Default $false)) {
        $roleText = "$roleText (Delegation)"
    }

    $terminationText = [string] (Get-SafeProperty -InputObject $Session -Name 'TerminationRoleName')

    if ($terminationText -and [bool] (Get-SafeProperty -InputObject $Session -Name 'TerminationRoleReady' -Default $false)) {
        if ([bool] (Get-SafeProperty -InputObject $Session -Name 'TerminationRoleDelegated' -Default $false)) {
            $terminationText = "$terminationText (Delegation)"
        }

        $roleText = "$roleText; Beenden: $terminationText"
    }

    return $roleText
}

function Test-RoleActivatedInRun {
    <#
    .SYNOPSIS
        Prüft, ob dieser Lauf in der Sitzung eine Rolle über PIM aktiviert hat: die Rolle des Tenants oder die zum Beenden.
    .DESCRIPTION
        Auch eine Sitzung, die danach scheitert, behält den Wert: Die Rolle bleibt in PIM aktiviert, und das Ergebnis
        muss das zeigen.
    #>
    param(
        [AllowNull()]
        [object] $Session
    )

    if ($null -eq $Session) {
        return $false
    }

    return [bool] (
        (Get-SafeProperty -InputObject $Session -Name 'RoleActivated' -Default $false) -or
        (Get-SafeProperty -InputObject $Session -Name 'TerminationRoleActivated' -Default $false)
    )
}

function Initialize-GovernanceRole {
    <#
    .SYNOPSIS
        Bereitet die Rolle eines angemeldeten Tenants vor: wählen, aktivieren oder erneuern, frisches Token, Zugriff und Laufzeit prüfen.
    .DESCRIPTION
        Für Master und Member gleich, nach der ersten Anmeldung (Connect-GovernanceTenant) und innerhalb von
        Use-GovernanceSession mit derselben Sitzung:
          1. PIM-Zustand lesen: /me, die aktiven Zuweisungen (ein Aufruf) und, falls 'Tenant Governance
             Administrator' nicht aktiv ist, die berechtigten (ein Aufruf).
          2. Rolle in fester Reihenfolge wählen (Resolve-GovernanceRole). Gibt es keine passende Rolle, bricht die
             Funktion mit Konto, Tenant und beiden Rollennamen ab. Wird 'Global Administrator' verwendet (aktiv oder
             zu aktivieren), meldet die Funktion eine Warnung, weil die Rolle weitreichender als nötig ist.
          3. Ist die Rolle aktiv, wird die Restlaufzeit aus dem spätesten Ende (endDateTime) aller aktiven Zuweisungen
             der Rolle berechnet und protokolliert (Get-RoleLifetime). Bleiben weniger als 15 Minuten, wird die Rolle
             vor dem ersten Governance-Aufruf erneuert (Schritt 5), aber nur, wenn alle aktiven Zuweisungen per PIM
             aktiviert wurden (assignmentType 'Activated'), die Aktivierung mindestens 5 Minuten zurückliegt
             (Assert-RoleRenewable) und -RenewExpiringRole gesetzt ist (Assert-RenewalRequested). Sonst stoppt die
             Funktion mit einer klaren Meldung und deaktiviert nichts; ohne -RenewExpiringRole nennt sie, die Rolle im
             Entra Admin Center zu deaktivieren und das Skript erneut zu starten.
          4. Genau ein Lesezugriff auf die Tenant-Governance-API, bevor etwas aktiviert wird. Jeder HTTP-403 zählt
             für den Schutzschalter der Engine; bei einer nur berechtigten Rolle ist HTTP 403 hier erwartet. Bei
             einer Erneuerung entfällt dieser Lesezugriff: Sie beginnt vor dem ersten Governance-Aufruf.
          5. Aktivierungsdauer bestimmen (Resolve-ActivationDuration: die Vorgabe des Operators oder keine; die
             PIM-Richtlinie wird nie gelesen). Berechtigte Rolle per PIM aktivieren (selfActivate; ohne Vorgabe des
             Operators ohne eigene Dauer) oder bald ablaufende Rolle erneuern (Invoke-GovernanceRoleRenewal: selfDeactivate, warten,
             selfActivate) und die aktive Zuweisung abwarten; deren Ende ergibt die Restlaufzeit. Unter -WhatIf
             entfällt beides und wird nur protokolliert; die Sitzung meldet RoleSkippedByWhatIf und beschreibt den
             Plan in RolePlan.
          6. Frische des Tokens nur am Claim wids prüfen (nie iat gegen den Rollenbeginn). Fehlt die Rolle, folgt
             genau eine zweite Anmeldung mit demselben Konto (Update-GovernanceSessionToken). Nach einer Erneuerung
             folgt sie immer, und die Rolle muss im neuen Token im Claim wids stehen.
          7. Wurde die Rolle aktiviert oder erneuert oder das Token ersetzt, folgt ein zweiter Lesezugriff, der
             HTTP 200 liefern muss. Nach einer Aktivierung durch das Skript ist dafür einmal HTTP 403 (Replikation)
             erlaubt.
          8. Ende der Rolle (das späteste Ende unter allen aktiven Zuweisungen der Rolle) festhalten und die
             Restlaufzeit prüfen (mindestens 15 Minuten).
        Ergebnis: Die Sitzung hält RoleName, RoleDefinitionId, RoleActivated (auch nach einer Erneuerung), RoleEndUtc
        und RoleReady.

        Delegation (nur Member): Meldet sich ein Master-Konto an (Claim idp mit der ID des Masters, Test-MasterAccount)
        und trägt das Token im Claim wids die Rolle 'Tenant Governance Administrator' oder sonst 'Global Administrator'
        (dann mit WARNING), übernimmt Initialize-DelegatedRole die Rolle aus dem Token, bevor irgendein Aufruf erfolgt:
        kein /me, keine PIM-Abfrage, keine Aktivierung, keine zweite Anmeldung, kein Rollenende (die Restlaufzeit zählt
        allein am Token). Die Rollen-IDs hat die Master-Sitzung aus ihren Abfragen gemerkt (Register-GovernanceRoleId);
        die Funktion selbst sammelt sie im Master aus den PIM-Zuweisungen. Jedes andere Konto nimmt unverändert den Weg
        über PIM, auch wenn seine Rolle schon im Token steht. Dann ist /me der erste Aufruf: Lehnt Graph die
        PIM-Abfrage eines Members mit HTTP 400 ab ("Current authenticated context is not valid ..."; das Konto hat kein
        Benutzerobjekt), obwohl das Token das Konto nicht als Master-Konto zeigte, gilt dieselbe Rolle aus dem Token (ein
        abgelehnter Aufruf mehr). Steht dort keine der beiden Rollen, protokolliert die Funktion die Rollen-IDs im Token
        und stoppt mit "Das Konto ist ein delegierter Administrator ohne Benutzerobjekt und hat die Rolle nicht im
        Token. Gruppenmitgliedschaft im Master und die Rolle im Template prüfen."

        Die Rolle zum Beenden einer Beziehung wird nicht hier, sondern erst in der Phase BEENDEN vorbereitet
        (Resolve-TerminationPrerequisite), nachdem Abgleich, Anlegen, Annahme und Prüfung der Requests abgeschlossen sind.
    .PARAMETER DurationMinutes
        Optional. Vorgabe des Operators für die Aktivierungsdauer (-RoleActivationDurationMinutes). Ohne Angabe sendet
        selfActivate keine eigene Dauer; es gibt keine feste Standarddauer.
    .PARAMETER RenewExpiringRole
        Erlaubt das Deaktivieren und Neuaktivieren einer bald ablaufenden, per PIM aktivierten Rolle (selfDeactivate).
        Ohne den Schalter deaktiviert die Funktion nie eine Rolle.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [ValidateRange(1, 1440)]
        [int] $DurationMinutes,

        [switch] $RenewExpiringRole,

        [ValidateNotNullOrEmpty()]
        [string] $Justification = $script:DefaultActivationJustification,

        [string] $TicketNumber = '',

        [string] $TicketSystem = '',

        [int] $ActivationTimeoutSeconds = 60
    )

    Assert-ActiveSession -Session $Session

    if ($null -eq $Session.Claims) {
        throw (
            "Die Sitzung für den Tenant '$($Session.TenantFqdn)' ist nicht angemeldet; vor der Rollenvorbereitung " +
            'muss Connect-GovernanceTenant laufen.'
        )
    }

    $fqdn = $Session.TenantFqdn
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $delegatedRole = [pscustomobject]@{ Decision = 'None' }

    # Ein Master-Konto (Delegation, GDAP) hat im Member kein Benutzerobjekt: /me und die PIM-Abfragen scheitern mit
    # HTTP 400. Seine Rolle steht im Claim wids des gehaltenen Tokens. Deshalb prüft das Skript zuerst das Token, bevor ein
    # Aufruf erfolgt. Ein anderes Konto (mit Benutzerobjekt) nimmt unverändert den Weg über PIM, auch wenn seine Rolle
    # schon im Token steht; sonst gingen das Rollenende und die Erneuerung verloren.
    if ($Session.Kind -eq 'Member') {
        $delegatedRole = Resolve-DelegatedRole -Claims $Session.Claims

        if ($delegatedRole.Decision -eq 'Delegated' -and (Test-MasterAccount -Claims $Session.Claims -MasterTenantId $Session.ForbiddenTenantId)) {
            Initialize-DelegatedRole -Session $Session -Role $delegatedRole -Detected Token

            return
        }
    }

    try {
        $principal = Get-SignedInPrincipalId
        $activeRoles = @(Get-GovernanceRoleInstance -Kind Active)
        $eligibleRoles = @()
        $primaryActive = @(
            $activeRoles | Where-Object { [string]::Equals([string] $_.RoleName, $script:PrimaryGovernanceRoleName, $comparison) }
        )

        if ($primaryActive.Count -eq 0) {
            $eligibleRoles = @(Get-GovernanceRoleInstance -Kind Eligible)
        }
    }
    catch {
        if ($Session.Kind -eq 'Member' -and (Test-NoUserObjectFailure -ErrorRecord $_)) {
            # Das Token erkannte das Konto nicht als Master-Konto (kein idp des Masters); steht die Rolle im Token, gilt sie.
            if ($delegatedRole.Decision -eq 'Delegated') {
                Initialize-DelegatedRole -Session $Session -Role $delegatedRole -Detected Refusal

                return
            }

            Write-TokenRoleLog -Session $Session

            throw (
                'Das Konto ist ein delegierter Administrator ohne Benutzerobjekt und hat die Rolle nicht im Token. ' +
                'Gruppenmitgliedschaft im Master und die Rolle im Template prüfen.'
            )
        }

        $failure = Get-PimFailureMessage -ErrorRecord $_
        throw "Die Prüfung der PIM-Rollen in '$fqdn' ist fehlgeschlagen: $failure"
    }

    # Die Rollen-IDs der Master-Sitzung dienen später den Member-Konten ohne Benutzerobjekt (Delegation).
    if ($Session.Kind -eq 'Master') {
        foreach ($listedRole in @($activeRoles) + @($eligibleRoles)) {
            Register-GovernanceRoleId -Name ([string] $listedRole.RoleName) -Id ([string] $listedRole.RoleDefinitionId)
        }
    }

    $role = Resolve-GovernanceRole -ActiveRoles $activeRoles -EligibleRoles $eligibleRoles

    if ($role.Decision -eq 'None') {
        throw (
            "Das Konto '$($Session.Account)' besitzt im Tenant '$fqdn' ($($Session.TenantId)) weder eine aktive noch " +
            "eine in PIM aktivierbare Zuweisung für die Rollen '$($script:PrimaryGovernanceRoleName)' oder " +
            "'$($script:FallbackGovernanceRoleName)'. Ohne eine dieser Rollen können die Handshake-Operationen nicht " +
            'ausgeführt werden.'
        )
    }

    $Session.RoleName = $role.RoleName
    $Session.RoleDefinitionId = $role.RoleDefinitionId

    $operatorMinutes = if ($PSBoundParameters.ContainsKey('DurationMinutes')) { $DurationMinutes } else { $null }
    $activeEntries = @($role.ActiveEntries)
    $lifetime = $null
    $renew = $false
    $remainingText = ''

    # Die Restlaufzeit einer aktiven Rolle zählt vom spätesten Ende aller ihrer aktiven Zuweisungen.
    if ($role.Decision -eq 'UseActive') {
        $lifetime = Get-RoleLifetime -Entries $activeEntries
        $renew = [bool] $lifetime.TooShort
        $remainingText = if ($null -eq $lifetime.Minutes) { 'unbefristet' } else { "$($lifetime.Minutes) Minuten" }
    }

    # Global Administrator ist weitreichender als nötig; ob aktiv oder zu aktivieren, die Verwendung wird einmal je Rolle und Tenant gewarnt.
    if ($role.IsFallback) {
        $usage = if ($role.Decision -eq 'Activate') {
            'ist berechtigt und wird aktiviert'
        }
        elseif ($renew -and $RenewExpiringRole) {
            "ist bereits aktiv, Restlaufzeit $remainingText, und wird erneuert"
        }
        else {
            "ist bereits aktiv, Restlaufzeit $remainingText"
        }
        Write-RoleFallbackWarning -Session $Session -RoleDisplayName ([string] $role.RoleName) -Message (
            "Rückfall auf '$($role.RoleName)' in '$fqdn': '$($script:PrimaryGovernanceRoleName)' ist weder aktiv " +
            "noch in PIM berechtigt. '$($role.RoleName)' $usage; die Rolle ist weitreichender als für den " +
            'Handshake nötig.'
        )
    }

    # Genau ein Lesezugriff vor einer Aktivierung: Bei einer nur berechtigten Rolle ist HTTP 403 erwartet. Eine
    # Erneuerung beginnt dagegen vor dem ersten Governance-Aufruf; danach folgen die zweite Anmeldung und der Lesezugriff.
    $heldTokenHasRole = $Session.Claims.Wids -contains $role.RoleDefinitionId

    if (-not $renew) {
        $before = Test-GovernanceAccess -Session $Session
        $beforeLabel = if ($role.Decision -eq 'Activate') { ' vor der Aktivierung' } else { '' }

        if ($before.Success) {
            Write-Log -Detail -Message "Governance-Lesezugriff in '$fqdn'${beforeLabel}: HTTP 200."
        }
        elseif ($before.StatusCode -eq 403 -and ($role.Decision -eq 'Activate' -or -not $heldTokenHasRole)) {
            Write-Log -Detail -Message (
                "Governance-Lesezugriff in '$fqdn'${beforeLabel}: HTTP 403 (erwartet; die Rolle ist im gehaltenen " +
                'Token noch nicht wirksam).'
            )
        }
        else {
            throw "Der Governance-Lesezugriff in '$fqdn' ist mit der Rolle '$($role.RoleName)' fehlgeschlagen: $($before.Message)"
        }
    }

    $activated = $false
    $renewed = $false

    if ($role.Decision -eq 'Activate' -or $renew) {
        if ($renew) {
            $renewNote = if ($RenewExpiringRole) { 'die Rolle wird erneuert (-RenewExpiringRole)' } else { 'ohne -RenewExpiringRole wird sie nicht erneuert' }
            Write-Log -Message (
                "Rolle '$($role.RoleName)' ist in $fqdn bereits aktiv, Restlaufzeit $remainingText " +
                "(gültig bis $(Format-UtcAndLocalTime -Utc $lifetime.EndUtc)); erforderlich sind mindestens " +
                "$($script:MinimumRemainingMinutes) Minuten, $renewNote."
            )
            Assert-RoleRenewable -Entries $activeEntries -Lifetime $lifetime -TenantFqdn $fqdn
            $requestParameters = @{
                Lifetime          = $lifetime
                RoleEntry         = $role.Entry
                TenantFqdn        = $fqdn
                RenewExpiringRole = [bool] $RenewExpiringRole
            }
            Assert-RenewalRequested @requestParameters
        }

        $durationParameters = @{
            RoleEntry       = $role.Entry
            TenantFqdn      = $fqdn
            OperatorMinutes = $operatorMinutes
        }
        $duration = Resolve-ActivationDuration @durationParameters
        $minutes = $duration.Minutes
        $durationText = if ($null -ne $minutes) { "für $minutes Minuten" } else { 'ohne eigene Dauer (der Tenant legt sie fest)' }
        $durationAction = if ($null -ne $minutes) { "Dauer: $minutes Minuten" } else { 'ohne eigene Dauer' }

        if ($renew) {
            $plan = "ist aktiv, hat aber nur noch $remainingText Restlaufzeit, und würde deaktiviert und $durationText neu aktiviert"
            $action = "PIM-Rolle erneuern (deaktivieren, danach aktivieren; $durationAction)"
        }
        else {
            $plan = "ist berechtigt, aber nicht aktiv, und würde $durationText aktiviert"
            $action = "PIM-Rolle aktivieren ($durationAction)"
        }

        if (-not $PSCmdlet.ShouldProcess("$($role.RoleName) ($fqdn)", $action)) {
            Write-Log -Message "WhatIf: Die Rolle '$($role.RoleName)' in $fqdn $plan."
            $Session.RolePlan = $plan
            $Session.RoleSkippedByWhatIf = $true

            return
        }

        # Ohne Vorgabe des Operators enthält selfActivate keine Dauer; dann steht -DurationMinutes nicht in der Übergabe.
        if ($renew) {
            $renewalParameters = @{
                PrincipalId    = $principal.Id
                RoleEntry      = $role.Entry
                TenantFqdn     = $fqdn
                Justification  = $Justification
                TicketNumber   = $TicketNumber
                TicketSystem   = $TicketSystem
                TimeoutSeconds = $ActivationTimeoutSeconds
            }

            if ($null -ne $minutes) {
                $renewalParameters.DurationMinutes = $minutes
            }

            $activeEntries = @(Invoke-GovernanceRoleRenewal @renewalParameters)
            $activated = $true
            $renewed = $true
            # Sofort festhalten: Scheitert ein späterer Schritt, ist die Rolle in PIM trotzdem neu aktiviert.
            $Session.RoleActivated = $true
            $Session.ForbiddenRetryRemaining = 1
            $grantedMinutes = Get-RoleActivatedMinutes -Entries $activeEntries
            $grantedText = if ($null -ne $grantedMinutes) { "für $grantedMinutes Minuten" } else { 'ohne Ende' }
            Write-Log -Symbol Done -Message "Rolle erneuert: Restlaufzeit vorher $($lifetime.Minutes) Minuten, aktiviert $grantedText"
        }
        else {
            Write-Log -Symbol Action -Message (
                "Die Rolle '$($role.RoleName)' ist in $fqdn noch nicht aktiv. Aktiviere sie über PIM $durationText..."
            )

            $enableParameters = @{
                PrincipalId   = $principal.Id
                RoleEntry     = $role.Entry
                Justification = $Justification
                TicketNumber  = $TicketNumber
                TicketSystem  = $TicketSystem
            }

            if ($null -ne $minutes) {
                $enableParameters.DurationMinutes = $minutes
            }

            $activation = Enable-GovernancePimRole @enableParameters
            $activeEntries = @(Wait-GovernanceRoleActivation -RoleEntry $role.Entry -TimeoutSeconds $ActivationTimeoutSeconds)
            $activated = -not $activation.AlreadyActive
            # Sofort festhalten: Scheitert ein späterer Schritt, ist die Rolle in PIM trotzdem aktiviert.
            $Session.RoleActivated = $activated
            $untilUtc = Get-RoleEndUtc -Entries $activeEntries
            $untilText = if ($null -ne $untilUtc) { ", gültig bis $(Format-UtcAndLocalTime -Utc $untilUtc)" } else { '' }

            if ($activated) {
                # Ohne eigene Dauer zeigt nur die neue Zuweisung, wie lange der Tenant die Rolle gewährt.
                $grantedMinutes = if ($null -eq $minutes) { Get-RoleActivatedMinutes -Entries $activeEntries } else { $null }
                $tenantText = if ($null -ne $grantedMinutes) { ", vom Tenant festgelegte Dauer: $grantedMinutes Minuten" } else { '' }
                Write-Log -Symbol Done -Message "PIM-Rolle '$($role.RoleName)' in $fqdn aktiviert (Status: $($activation.Status)$untilText$tenantText)."
                $Session.ForbiddenRetryRemaining = 1
            }
            else {
                Write-Log -Symbol Info -Message "Rolle '$($role.RoleName)' war in $fqdn bereits aktiv$untilText."
            }
        }
    }
    else {
        $untilText = if ($null -ne $lifetime.EndUtc) { " (gültig bis $(Format-UtcAndLocalTime -Utc $lifetime.EndUtc))" } else { '' }
        # Die Zeile mit der Restlaufzeit unten zeigt dasselbe auf der Konsole.
        Write-Log -Detail -Message "Rolle '$($role.RoleName)' ist in $fqdn bereits aktiv, Restlaufzeit $remainingText$untilText."
    }

    # Die Frische des Tokens zeigt allein der Claim wids; iat wird nie mit dem Rollenbeginn verglichen. Nach einer
    # Erneuerung stammt das gehaltene Token aus der alten Aktivierung und wird in jedem Fall ersetzt.
    $refreshed = $false
    $heldWids = @(Get-SafeArray -InputObject $Session.Claims -Name 'Wids')

    if ($renewed) {
        $null = Update-GovernanceSessionToken -Session $Session -RoleEntry $role.Entry -AfterRenewal
        $refreshed = $true
    }
    elseif ($heldWids -contains [string] $role.Entry.RoleDefinitionId) {
        Write-Log -Detail -Message "Das Zugriffstoken enthält die Rolle '$($role.RoleName)' (Claim wids)."
    }
    else {
        $null = Update-GovernanceSessionToken -Session $Session -RoleEntry $role.Entry
        $refreshed = $true
    }

    if ($activated -or $refreshed) {
        $after = Test-GovernanceAccess -Session $Session

        if (-not $after.Success) {
            throw (
                "Der Governance-Lesezugriff in '$fqdn' schlägt auch mit der Rolle '$($role.RoleName)' im Token " +
                "fehl: $($after.Message)"
            )
        }

        Write-Log -Detail -Message "Governance-Lesezugriff in '$fqdn' mit der Rolle im Token: HTTP 200."
    }

    $Session.ForbiddenRetryRemaining = 0
    $Session.RoleActivated = $activated
    $Session.RoleEndUtc = Get-RoleEndUtc -Entries $activeEntries
    $sessionLifetime = Assert-SessionLifetime -Session $Session
    $Session.RoleReady = $true

    $stateText = if ($renewed) { 'erneuert' } elseif ($activated) { 'neu aktiviert' } else { 'bereits aktiv' }
    # Die ausführliche Zeile steht in der Logdatei; auf der Konsole zeigt die kurze Zeile dasselbe.
    Write-Log -Detail -Message (
        "Rolle '$($role.RoleName)' in ${fqdn}: $stateText; Restlaufzeit $($sessionLifetime.RemainingMinutes) Minuten " +
        "(begrenzt durch: $($sessionLifetime.LimitedBy)); Anmeldungen: $($Session.SignInCount)."
    )
    Write-Log -Symbol Done -Message "Rolle '$($role.RoleName)' ($stateText): $(Get-RemainingTimeText -Lifetime $sessionLifetime)"
}

function Resolve-TerminationRolePlan {
    <#
    .SYNOPSIS
        Wählt die Rolle zum Beenden einer Beziehung auf dem Weg über PIM in fester Reihenfolge; die Funktion liest nichts.
    .DESCRIPTION
        Reihenfolge wie bei Resolve-GovernanceRole, aber mit den Rollen zum Beenden:
          a. 'Tenant Governance Relationship Administrator' aktiv: verwenden (UseActive).
          b. 'Tenant Governance Relationship Administrator' berechtigt: aktivieren (Activate).
          c. 'Global Administrator' aktiv: verwenden (UseActive), IsFallback ist gesetzt.
          d. 'Global Administrator' berechtigt: aktivieren (Activate), IsFallback ist gesetzt.
          e. Keine der Rollen: Decision None.
        'Tenant Governance Administrator' genügt zum Beenden nicht und zählt nie. Ist die gewählte Rolle dieselbe wie
        die Rolle des Members (-PrimaryRole, etwa 'Global Administrator' als Rückfall für beide Zwecke), ist Same
        gesetzt: Die Rolle wird weder ein zweites Mal aktiviert noch ein zweites Mal geprüft.
    .PARAMETER PrimaryRole
        Das Ergebnis von Resolve-GovernanceRole für die Rolle des Members.
    .OUTPUTS
        Das Ergebnis von Resolve-GovernanceRole mit der zusätzlichen Eigenschaft Same.
    #>
    param(
        [object[]] $ActiveRoles = @(),

        [object[]] $EligibleRoles = @(),

        [Parameter(Mandatory)]
        [object] $PrimaryRole
    )

    $plan = Resolve-GovernanceRole -ActiveRoles $ActiveRoles -EligibleRoles $EligibleRoles -RoleOrder $script:TerminationRoleNames
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $same = ($plan.Decision -ne 'None') -and
        [string]::Equals([string] $plan.RoleDefinitionId, [string] $PrimaryRole.RoleDefinitionId, $comparison)

    return ($plan | Add-Member -NotePropertyName Same -NotePropertyValue $same -PassThru)
}

# ---------------------------------------------------------------------------
# Governance-Aufrufe
# ---------------------------------------------------------------------------

function Get-GovernanceRelationship {
    <#
    .SYNOPSIS
        Liest die Governance-Beziehungen eines Members, an denen der angemeldete Tenant beteiligt ist.
    .DESCRIPTION
        Serverseitig wird nur nach governedTenantId gefiltert (einzelnes, dokumentiertes Prädikat); alle weiteren
        Bedingungen werden clientseitig geprüft. Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [string] $GoverningTenantId = ''
    )

    Assert-SessionKind -Kind Master -Operation 'Get-GovernanceRelationship'

    foreach ($tenantId in @($GovernedTenantId, $GoverningTenantId)) {
        if ($tenantId -and $tenantId -notmatch $script:GuidPattern) {
            throw "Ungültige Tenant-ID: $tenantId"
        }
    }

    $filter = "governedTenantId eq '$GovernedTenantId'"
    $uri = '{0}?$filter={1}' -f $script:RelationshipsEndpoint, [uri]::EscapeDataString($filter)

    foreach ($relationship in @(Get-GraphCollection -Uri $uri)) {
        $governed = [string] (Get-SafeProperty -InputObject $relationship -Name 'governedTenantId')
        $governing = [string] (Get-SafeProperty -InputObject $relationship -Name 'governingTenantId')

        if ($governed -ne $GovernedTenantId) {
            continue
        }

        if ($GoverningTenantId -and $governing -ne $GoverningTenantId) {
            continue
        }

        # Der Snapshot nennt die Rollen, die der Master seinen Gruppen im Member gewährt (Rollen-IDs für die Delegation).
        Register-SnapshotRoleId -Snapshot (Get-SafeProperty -InputObject $relationship -Name 'policySnapshot')

        $relationship
    }
}

function Test-ManagedRelationship {
    <#
    .SYNOPSIS
        Prüft, ob eine Beziehung für den Handshake zählt: aktiv, nicht automatisch angelegt (createdType
        'addOnTenant') und nicht auf Basis des Systemtemplates 'default'.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Relationship
    )

    $status = [string] (Get-SafeProperty -InputObject $Relationship -Name 'status')
    $createdType = [string] (Get-SafeProperty -InputObject $Relationship -Name 'createdType')
    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'
    $policyId = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')

    return ($status -eq 'active') -and ($createdType -ne 'addOnTenant') -and ($policyId -ne 'default')
}

function Assert-InvitationsEnabled {
    <#
    .SYNOPSIS
        Bricht ab, wenn im Master (angemeldeter Tenant) Einladungen deaktiviert sind (canReceiveInvitations).
    .DESCRIPTION
        Die Einstellung ist standardmäßig aus. Das Skript liest sie nur; das Einschalten ist eine einmalige
        Einrichtung im Master (PATCH /directory/tenantGovernance/settings mit canReceiveInvitations = true und
        der Berechtigung TenantGovernance-Setting.ReadWrite.All). Der Aufruf gehört in die Master-Sitzung.
    #>
    Assert-SessionKind -Kind Master -Operation 'Assert-InvitationsEnabled'

    try {
        $setting = Invoke-Graph -Method GET -Uri $script:SettingsEndpoint
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        throw "Die Einstellung für Einladungen konnte im Master nicht gelesen werden: $failure"
    }

    $enabled = Get-SafeProperty -InputObject $setting -Name 'canReceiveInvitations' -Default $false

    if ($enabled -ne $true) {
        throw (
            'Im Master sind Einladungen deaktiviert (canReceiveInvitations = false), daher kann kein Member ' +
            'eine Einladung senden. Einstellung im Master aktivieren (PATCH ' +
            '/directory/tenantGovernance/settings mit canReceiveInvitations = true, Berechtigung ' +
            'TenantGovernance-Setting.ReadWrite.All) und das Skript erneut starten.'
        )
    }
}

function ConvertTo-InvitationObject {
    <#
    .SYNOPSIS
        Überführt eine Graph-Einladung in ein Objekt mit normalisierten Zeitstempeln (UTC).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    return [pscustomobject]@{
        Id                  = [string] (Get-SafeProperty -InputObject $Item -Name 'id')
        GoverningTenantId   = [string] (Get-SafeProperty -InputObject $Item -Name 'governingTenantId')
        GovernedTenantId    = [string] (Get-SafeProperty -InputObject $Item -Name 'governedTenantId')
        GoverningTenantName = [string] (Get-SafeProperty -InputObject $Item -Name 'governingTenantName')
        GovernedTenantName  = [string] (Get-SafeProperty -InputObject $Item -Name 'governedTenantName')
        CreatedUtc          = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Item -Name 'createdDateTime')
        ExpirationUtc       = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Item -Name 'expirationDateTime')
    }
}

function Get-GovernanceInvitation {
    <#
    .SYNOPSIS
        Liest die Einladungen eines Members an einen Master, die späteste Ablaufzeit zuerst.
    .DESCRIPTION
        Die Liste enthält Einladungen, bei denen der angemeldete Tenant Governing oder Governed Tenant ist.
        Serverseitig wird nur nach governedTenantId gefiltert (einzelnes, dokumentiertes Prädikat); Master,
        Member und Ablauf werden clientseitig geprüft. Mit -ValidOnly bleiben nur Einladungen, deren
        expirationDateTime in der Zukunft liegt. Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GoverningTenantId,

        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [switch] $ValidOnly
    )

    foreach ($tenantId in @($GoverningTenantId, $GovernedTenantId)) {
        if ($tenantId -notmatch $script:GuidPattern) {
            throw "Ungültige Tenant-ID: $tenantId"
        }
    }

    $filter = "governedTenantId eq '$GovernedTenantId'"
    $uri = '{0}?$filter={1}' -f $script:InvitationsEndpoint, [uri]::EscapeDataString($filter)
    $now = [DateTime]::UtcNow
    $invitations = [System.Collections.Generic.List[object]]::new()

    foreach ($item in @(Get-GraphCollection -Uri $uri)) {
        $invitation = ConvertTo-InvitationObject -Item $item

        if ($invitation.GoverningTenantId -ne $GoverningTenantId -or $invitation.GovernedTenantId -ne $GovernedTenantId) {
            continue
        }

        if ($ValidOnly -and ($null -eq $invitation.ExpirationUtc -or $invitation.ExpirationUtc -le $now)) {
            continue
        }

        $invitations.Add($invitation)
    }

    $invitations | Sort-Object -Property ExpirationUtc -Descending
}

function New-GovernanceInvitation {
    <#
    .SYNOPSIS
        Sendet im angemeldeten Tenant (Member) eine Governance-Einladung an den Master.
    .DESCRIPTION
        POST /directory/tenantGovernance/governanceInvitations (v1.0) mit governingTenantId als einziger
        Pflichteigenschaft; erwartet wird HTTP 201 mit dem Einladungsobjekt. Die Rolle 'Tenant Governance
        Administrator' ist nötig; ein HTTP 403 weist auf eine fehlende oder nicht aktivierte Rolle hin. Der Aufruf
        gehört in die Member-Sitzung.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GoverningTenantId
    )

    Assert-SessionKind -Kind Member -Operation 'New-GovernanceInvitation'

    if ($GoverningTenantId -notmatch $script:GuidPattern) {
        throw "Ungültige Tenant-ID: $GoverningTenantId"
    }

    $body = [ordered]@{ governingTenantId = $GoverningTenantId }
    $response = Invoke-Graph -Method POST -Uri $script:InvitationsEndpoint -Body $body
    $invitation = ConvertTo-InvitationObject -Item $response

    if (-not $invitation.Id) {
        throw 'Die Antwort auf die Einladung enthält keine ID.'
    }

    return $invitation
}

function Confirm-GovernanceInvitation {
    <#
    .SYNOPSIS
        Bestätigt im Master (Graph, nicht die Statusdatei), dass die Einladung des Members sichtbar und gültig ist.
    .DESCRIPTION
        Wiederholt mit Backoff (2, 4, 8, 16, danach 30 Sekunden), weil neue Einladungen im Master erst nach einer
        Replikationsverzögerung erscheinen können. Ist die gemeldete Einladung nicht darunter, aber eine andere
        gültige Einladung desselben Members sichtbar, wird diese verwendet und eine Warnung ausgegeben.
        Nach Ablauf von -TimeoutSeconds ohne gültige Einladung wird $null geliefert. Der Aufruf gehört in die
        Master-Sitzung.
    .OUTPUTS
        Die Einladung (ConvertTo-InvitationObject) oder $null.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [string] $ExpectedInvitationId = '',

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Master -Operation 'Confirm-GovernanceInvitation'

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $delay = 2
    $attempt = 0

    while ($true) {
        $attempt++
        $parameters = @{
            GoverningTenantId = $MasterTenantId
            GovernedTenantId  = $MemberTenantId
            ValidOnly         = $true
        }
        $invitations = @(Get-GovernanceInvitation @parameters)

        if ($invitations.Count -gt 0) {
            $reported = @($invitations | Where-Object { $_.Id -eq $ExpectedInvitationId })

            if ($reported.Count -gt 0) {
                return $reported[0]
            }

            if ($ExpectedInvitationId) {
                Write-Log -Level WARN -Message (
                    "Die gemeldete Einladung $ExpectedInvitationId ist im Master nicht sichtbar; " +
                    "verwendet wird die gültige Einladung $($invitations[0].Id)."
                )
            }

            return $invitations[0]
        }

        $remaining = ($deadline - [DateTime]::UtcNow).TotalSeconds

        if ($remaining -le 0) {
            return $null
        }

        $wait = [int] [Math]::Min($delay, [Math]::Ceiling($remaining))
        Write-Log -Message (
            "Die Einladung ist im Master noch nicht sichtbar (Propagation, Versuch $attempt). " +
            "Erneuter Versuch in $wait Sekunden."
        )
        Start-Sleep -Seconds $wait
        $delay = [Math]::Min(30, $delay * 2)
    }
}

# ---------------------------------------------------------------------------
# Template-Ermittlung (Phase 2, nur lesend)
# ---------------------------------------------------------------------------

function ConvertTo-TemplateVersionNumber {
    <#
    .SYNOPSIS
        Wandelt die Version eines Templates in eine ganze Zahl um; ist der Wert keine ganze Zahl, $null.
    .DESCRIPTION
        Graph liefert die Version als Text ('3'; die Dokumentation zeigt auch '1.0'). '3' und '3.0' ergeben 3.
        Leere Werte, Text und Versionen mit Nachkommaanteil (etwa '1.5') ergeben $null. Die Auswertung baut auf
        ConvertTo-GovernanceVersion auf, damit '1' und '1.0' im ganzen Skript gleich gelesen werden.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    $version = ConvertTo-GovernanceVersion -Value $Value

    if ($null -eq $version -or $version.Minor -ne 0 -or $version.Build -gt 0 -or $version.Revision -gt 0) {
        return $null
    }

    return [int] $version.Major
}

function Get-ManagedTemplate {
    <#
    .SYNOPSIS
        Liest die Policy Templates des Masters aus Microsoft Graph und liefert die verwalteten Templates eines Präfixes.
    .DESCRIPTION
        Nur lesend: GET /directory/tenantGovernance/governancePolicyTemplates (v1.0) über Invoke-Graph, alle Seiten
        (@odata.nextLink). Die Templates kommen immer aus Graph; der Ordner governanceTemplates wird nie gelesen. Der
        Aufruf gehört in die Master-Sitzung (Berechtigung TenantGovernance-PolicyTemplate.Read.All).

        Verwaltet ist ein Template, dessen Anzeigename ohne Beachtung der Groß-/Kleinschreibung zu
        <Präfix>-Tier<n>-<nn> passt (das Präfix wird mit [regex]::Escape maskiert, n und nn sind Ziffern 0 bis 9).
        Nicht verwaltet und nie geliefert sind:
          - das Systemtemplate mit der ID 'default' (gezählt als DefaultSkipped),
          - Namen, die mit dem Präfix beginnen, aber nicht zum Muster passen, etwa Altnamen wie 'Bnk-Tier0-Global'
            (Warnung 'Nicht verwaltet' mit dem Namen; gezählt als UnmanagedPrefix),
          - alle anderen Namen, also Templates anderer Tenant-Gruppen (nur gezählt als OtherGroup, ohne Warnung).
        Die Ergebnisse sind nach Tier und dann nach Teil (jeweils numerisch) sortiert.
    .PARAMETER Prefix
        Template-Präfix der Tenant-Gruppe (Bnk, Atr oder Rss).
    .PARAMETER Statistic
        Optional. Eine Hashtable, die die Funktion mit den Zählwerten füllt: Managed, OtherGroup, UnmanagedPrefix
        und DefaultSkipped.
    .PARAMETER AllTemplate
        Optional. Eine Liste, die die Funktion mit Id und DisplayName aller gelesenen Templates füllt, auch mit denen
        anderer Gruppen und mit default. Phase 2 braucht sie, um Beziehungen ohne Template (Orphan) von Beziehungen zu
        Templates anderer Gruppen (OtherGroup) zu unterscheiden.
    .OUTPUTS
        Je Template ein Objekt mit Id, DisplayName, Version (ganze Zahl; $null, wenn Graph keine liefert), Tier, Part,
        RoleCount (Einträge in delegatedAdministrationRoleAssignments) und ApplicationCount (Einträge in
        multiTenantApplicationsToProvision). Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Prefix,

        [hashtable] $Statistic,

        [System.Collections.Generic.List[object]] $AllTemplate
    )

    Assert-SessionKind -Kind Master -Operation 'Get-ManagedTemplate'

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor
        [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $nameRegex = [regex]::new(('^{0}-Tier([0-9]+)-([0-9]+)$' -f [regex]::Escape($Prefix)), $options)
    $managed = [System.Collections.Generic.List[object]]::new()
    $otherGroup = 0
    $unmanagedPrefix = 0
    $defaultSkipped = 0

    foreach ($item in @(Get-GraphCollection -Uri $script:PolicyTemplatesEndpoint)) {
        $id = [string] (Get-SafeProperty -InputObject $item -Name 'id')
        $name = [string] (Get-SafeProperty -InputObject $item -Name 'displayName')

        # Die Rollen der Templates nennen Anzeigenamen und IDs (Rollen-IDs für die Delegation).
        Register-SnapshotRoleId -Snapshot $item

        if ($PSBoundParameters.ContainsKey('AllTemplate')) {
            $AllTemplate.Add([pscustomobject]@{ Id = $id; DisplayName = $name })
        }

        if ([string]::Equals($id, $script:DefaultTemplateId, $comparison)) {
            $defaultSkipped++
            continue
        }

        $match = $nameRegex.Match($name)
        $tier = 0
        $part = 0
        $isManaged = $match.Success -and
            [int]::TryParse($match.Groups[1].Value, [ref] $tier) -and
            [int]::TryParse($match.Groups[2].Value, [ref] $part)

        if (-not $isManaged) {
            if ($name.StartsWith($Prefix, $comparison)) {
                $unmanagedPrefix++
                Write-Log -Level WARN -Message (
                    "Nicht verwaltet: Das Template '$name' (ID $id) beginnt mit dem Präfix '$Prefix', passt aber " +
                    "nicht zum Muster '${Prefix}-Tier<n>-<nn>' und wird ignoriert."
                )
            }
            else {
                $otherGroup++
            }

            continue
        }

        $rawVersion = Get-SafeProperty -InputObject $item -Name 'version'
        $version = ConvertTo-TemplateVersionNumber -Value $rawVersion

        if ($null -eq $version) {
            Write-Log -Level WARN -Message (
                "Template '$name' (ID $id): Die Version '$([string] $rawVersion)' ist keine ganze Zahl und bleibt leer."
            )
        }

        $managed.Add([pscustomobject]@{
                Id               = $id
                DisplayName      = $name
                Version          = $version
                Tier             = $tier
                Part             = $part
                RoleCount        = @(Get-SafeArray -InputObject $item -Name 'delegatedAdministrationRoleAssignments').Count
                ApplicationCount = @(Get-SafeArray -InputObject $item -Name 'multiTenantApplicationsToProvision').Count
            })
    }

    if ($PSBoundParameters.ContainsKey('Statistic')) {
        $Statistic['Managed'] = $managed.Count
        $Statistic['OtherGroup'] = $otherGroup
        $Statistic['UnmanagedPrefix'] = $unmanagedPrefix
        $Statistic['DefaultSkipped'] = $defaultSkipped
    }

    $managed | Sort-Object -Property Tier, Part, DisplayName, Id
}

# ---------------------------------------------------------------------------
# Phase 2: Abgleich, Requests und Annahme
# ---------------------------------------------------------------------------

function ConvertTo-GovernanceVersion {
    <#
    .SYNOPSIS
        Wandelt eine Template- oder Snapshot-Version in ein Versionsobjekt um; bei Fehlern $null.
    .DESCRIPTION
        Graph liefert die Version als Text ('2', '1.0') oder als Zahl (1). Eine einzelne Ziffernfolge wird als
        '<n>.0' gelesen, damit '1' und '1.0' gleich sind.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return $null
    }

    $text = ([string] $Value).Trim()

    if ($text.Length -eq 0) {
        return $null
    }

    if ($text -notmatch '\.') {
        $text += '.0'
    }

    $version = $null

    if ([version]::TryParse($text, [ref] $version)) {
        return $version
    }

    return $null
}

function Get-VersionText {
    <#
    .SYNOPSIS
        Liefert eine Version als Text für Meldungen; ist keine Version lesbar, 'unbekannt'.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return 'unbekannt'
    }

    return [string] $Value
}

function Test-VersionEqual {
    <#
    .SYNOPSIS
        Vergleicht zwei Versionen als ganze Zahlen; ist eine Seite keine Version ($null), sind sie nicht gleich.
    #>
    param(
        [AllowNull()]
        [object] $Left,

        [AllowNull()]
        [object] $Right
    )

    if ($null -eq $Left -or $null -eq $Right) {
        return $false
    }

    return [int] $Left -eq [int] $Right
}

function Get-RelationshipPolicy {
    <#
    .SYNOPSIS
        Liest policyId und Version aus dem policySnapshot einer Beziehung (Version als ganze Zahl, sonst $null).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Relationship
    )

    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'

    return [pscustomobject]@{
        PolicyId = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')
        Version  = ConvertTo-TemplateVersionNumber -Value (Get-SafeProperty -InputObject $snapshot -Name 'version')
    }
}

function ConvertTo-GovernanceRequestObject {
    <#
    .SYNOPSIS
        Überführt einen Graph-Governance-Request in ein Objekt mit normalisierten Feldern.
    .DESCRIPTION
        Template und Version des Requests stehen im policySnapshot (policyId und version; die Version wird als ganze
        Zahl gelesen, sonst $null). Der Ablauf wird als UTC-Zeit geliefert. RoleCount und ApplicationCount zählen die
        Einträge von delegatedAdministrationRoleAssignments und multiTenantApplicationsToProvision des Snapshots;
        Snapshot ist das Rohobjekt für die Anzeige vor der Annahme.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    $snapshot = Get-SafeProperty -InputObject $Item -Name 'policySnapshot'

    return [pscustomobject]@{
        Id                = [string] (Get-SafeProperty -InputObject $Item -Name 'id')
        GoverningTenantId = [string] (Get-SafeProperty -InputObject $Item -Name 'governingTenantId')
        GovernedTenantId  = [string] (Get-SafeProperty -InputObject $Item -Name 'governedTenantId')
        Status            = [string] (Get-SafeProperty -InputObject $Item -Name 'status')
        PolicyId          = [string] (Get-SafeProperty -InputObject $snapshot -Name 'policyId')
        Version           = ConvertTo-TemplateVersionNumber -Value (Get-SafeProperty -InputObject $snapshot -Name 'version')
        ExpirationUtc     = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $Item -Name 'expirationDateTime')
        RoleCount         = @(Get-SafeArray -InputObject $snapshot -Name 'delegatedAdministrationRoleAssignments').Count
        ApplicationCount  = @(Get-SafeArray -InputObject $snapshot -Name 'multiTenantApplicationsToProvision').Count
        Snapshot          = $snapshot
    }
}

function Get-GovernanceRequest {
    <#
    .SYNOPSIS
        Liest die Governance-Requests zwischen einem Master und einem Member; mit -PendingOnly nur die offenen.
    .DESCRIPTION
        GET /directory/tenantGovernance/governanceRequests (v1.0, alle Seiten). Die Liste enthält Requests, bei denen
        der angemeldete Tenant Governing oder Governed Tenant ist. Serverseitig wird nur nach governedTenantId gefiltert
        (einzelnes Prädikat wie bei Beziehungen und Einladungen); Master, Member, Status und Ablauf werden
        clientseitig geprüft. Mit -PendingOnly bleiben Requests mit status pending, die nicht abgelaufen sind; fehlt
        expirationDateTime, gilt der Request als nicht abgelaufen. Der Aufruf gehört in die Sitzung der Art -Kind: der
        Master liest, was er angelegt hat, der Member, was er annehmen kann. Aufruf immer mit @(...).
    .OUTPUTS
        Objekte von ConvertTo-GovernanceRequestObject.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Master', 'Member')]
        [string] $Kind,

        [Parameter(Mandatory)]
        [string] $GoverningTenantId,

        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [switch] $PendingOnly
    )

    Assert-SessionKind -Kind $Kind -Operation 'Get-GovernanceRequest'

    foreach ($tenantId in @($GoverningTenantId, $GovernedTenantId)) {
        if ($tenantId -notmatch $script:GuidPattern) {
            throw "Ungültige Tenant-ID: $tenantId"
        }
    }

    $filter = "governedTenantId eq '$GovernedTenantId'"
    $uri = '{0}?$filter={1}' -f $script:RequestsEndpoint, [uri]::EscapeDataString($filter)
    $now = [DateTime]::UtcNow

    foreach ($item in @(Get-GraphCollection -Uri $uri)) {
        $found = ConvertTo-GovernanceRequestObject -Item $item

        if ($found.GoverningTenantId -ne $GoverningTenantId -or $found.GovernedTenantId -ne $GovernedTenantId) {
            continue
        }

        if ($PendingOnly) {
            if ($found.Status -ne 'pending') {
                continue
            }

            if ($null -ne $found.ExpirationUtc -and $found.ExpirationUtc -le $now) {
                continue
            }
        }

        $found
    }
}

function Test-GovernanceRequestRefusal {
    <#
    .SYNOPSIS
        Erkennt die Ablehnung eines Requests, weil für das Template schon eine aktive Beziehung besteht.
    .DESCRIPTION
        Als Ablehnung gilt HTTP 409 (Conflict) oder eine Fehlermeldung, die auf eine bestehende oder doppelte Beziehung
        hinweist ('already exists', 'active relationship', 'duplicate' und deutsche Entsprechungen). Der genaue Fehler
        von Microsoft Graph ist live zu prüfen. Der Aufrufer behandelt die Ablehnung nicht als Fehler, bestätigt aber
        über eine frische Leseabfrage, dass die aktive Beziehung wirklich besteht.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    if ((Get-GraphStatusCode -ErrorRecord $ErrorRecord) -eq 409) {
        return $true
    }

    $text = Get-GraphErrorText -ErrorRecord $ErrorRecord
    $pattern = '(?i)already\s+(exist|has|have|an?\s+active|active)|(active|existing)\s+(governance\s+)?relationship|duplicate|bereits\s+(vorhanden|eine\s+aktive|aktiv)'

    return [bool] ($text -match $pattern)
}

function New-GovernanceRequest {
    <#
    .SYNOPSIS
        Legt im Master einen Governance Request für einen Member an, der ein Policy Template trägt.
    .DESCRIPTION
        POST /directory/tenantGovernance/governanceRequests (v1.0) mit governedTenantId und
        tenantGovernancePolicyTemplate@odata.bind (vollständige Template-URL); erwartet wird HTTP 201 mit dem Request
        (id, status pending, policySnapshot). Der Aufruf gehört in die Master-Sitzung.

        Schlägt der Aufruf mit v1.0 fehl, folgt genau ein Rückfall auf beta (Entscheidung Lennart): POST an den
        beta-Endpunkt mit governancePolicyTemplate@odata.bind und der beta-URL des Templates; der Rückfall wird als
        WARN protokolliert. Kein Rückfall gibt es bei HTTP 401, 403 und 429 (die API-Version ist nicht die Ursache)
        und bei Fehlern ohne HTTP-Antwort (unklar, ob der Request angelegt wurde). Bei einem Serverfehler (HTTP 5xx)
        prüft die Funktion vor dem Rückfall, ob der v1.0-Aufruf den Request doch angelegt hat, und sendet dann keinen
        zweiten.

        Lehnt Microsoft Graph den Request ab, weil für das Template schon eine aktive Beziehung besteht
        (Test-GovernanceRequestRefusal), ist das kein Fehler: Die Funktion liefert Refused = $true. Ob die Beziehung
        besteht, prüft der Aufrufer.
    .OUTPUTS
        PSCustomObject mit Refused, Request (ConvertTo-GovernanceRequestObject; bei Refused $null), Api (v1.0 oder
        beta) und Message (Text der Ablehnung).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $GovernedTenantId,

        [Parameter(Mandatory)]
        [string] $TemplateId
    )

    Assert-SessionKind -Kind Master -Operation 'New-GovernanceRequest'

    if ($GovernedTenantId -notmatch $script:GuidPattern) {
        throw "Ungültige Tenant-ID: $GovernedTenantId"
    }

    if ($TemplateId -notmatch $script:SafeIdPattern) {
        throw "Ungültige Template-ID: $TemplateId"
    }

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $v1Body = [ordered]@{
        governedTenantId                            = $GovernedTenantId
        'tenantGovernancePolicyTemplate@odata.bind' = "$($script:PolicyTemplatesEndpoint)/$TemplateId"
    }
    $api = 'v1.0'
    $response = $null
    $v1Error = $null

    try {
        $response = Invoke-Graph -Method POST -Uri $script:RequestsEndpoint -Body $v1Body
    }
    catch {
        $v1Error = $_
    }

    if ($null -ne $v1Error) {
        $v1Text = (Get-GraphErrorText -ErrorRecord $v1Error).Trim()

        if (Test-GovernanceRequestRefusal -ErrorRecord $v1Error) {
            return [pscustomobject]@{ Refused = $true; Request = $null; Api = $api; Message = $v1Text }
        }

        $statusCode = Get-GraphStatusCode -ErrorRecord $v1Error

        if ($statusCode -eq 0 -or $statusCode -in @(401, 403, 429)) {
            throw $v1Error
        }

        if ($statusCode -ge 500) {
            # Bei einem Serverfehler ist offen, ob der Request trotzdem angelegt wurde: erst nachsehen, dann beta versuchen.
            $listParameters = @{
                Kind              = 'Master'
                GoverningTenantId = [string] $script:ActiveSession.TenantId
                GovernedTenantId  = $GovernedTenantId
                PendingOnly       = $true
            }
            $existing = @(
                Get-GovernanceRequest @listParameters |
                    Where-Object { [string]::Equals($_.PolicyId, $TemplateId, $comparison) }
            )

            if ($existing.Count -gt 0) {
                Write-Log -Level WARN -Message (
                    "Der v1.0-Aufruf für das Template $TemplateId meldete einen Serverfehler ($v1Text), der Request " +
                    "$($existing[0].Id) besteht aber; es wird kein zweiter gesendet."
                )

                return [pscustomobject]@{ Refused = $false; Request = $existing[0]; Api = $api; Message = '' }
            }
        }

        # Die Einzelheiten des Fehlers von v1.0 stehen in der Logdatei, auf der Konsole nur mit -Diagnostic; die Konsole zeigt
        # unten genau eine kurze Zeile je Lauf (Request über beta angelegt).
        Write-Log -Level WARN -Detail -Message (
            "Das Anlegen des Requests für das Template $TemplateId ist mit v1.0 fehlgeschlagen ($v1Text). " +
            'Einmaliger Rückfall auf beta (Schlüssel governancePolicyTemplate@odata.bind).'
        )

        $api = 'beta'
        $betaBody = [ordered]@{
            governedTenantId                      = $GovernedTenantId
            'governancePolicyTemplate@odata.bind' = "$($script:BetaPolicyTemplatesEndpoint)/$TemplateId"
        }
        $betaError = $null

        try {
            $response = Invoke-Graph -Method POST -Uri $script:BetaRequestsEndpoint -Body $betaBody
        }
        catch {
            $betaError = $_
        }

        if ($null -ne $betaError) {
            $betaText = (Get-GraphErrorText -ErrorRecord $betaError).Trim()

            if (Test-GovernanceRequestRefusal -ErrorRecord $betaError) {
                return [pscustomobject]@{ Refused = $true; Request = $null; Api = $api; Message = $betaText }
            }

            throw (
                "Der Request für das Template $TemplateId konnte weder mit v1.0 noch mit beta angelegt werden. " +
                "v1.0: $v1Text beta: $betaText"
            )
        }

        Write-Log -Detail -Message "Der Request für das Template $TemplateId wurde über beta angelegt."

        if (-not $script:BetaNoticeShown) {
            $script:BetaNoticeShown = $true
            Write-Log -Symbol Info -Message (
                'Request über beta angelegt (v1.0 lehnte ab; Einzelheiten in der Logdatei oder mit -Diagnostic).'
            )
        }
    }

    $request = if ($null -ne $response) { ConvertTo-GovernanceRequestObject -Item $response } else { $null }

    if ($null -eq $request -or -not $request.Id) {
        throw (
            "Die Antwort auf den Request enthält keine ID (API $api). Ob der Request angelegt wurde, ist unklar; die " +
            'offenen Requests des Members im Master prüfen.'
        )
    }

    return [pscustomobject]@{ Refused = $false; Request = $request; Api = $api; Message = '' }
}

function Approve-GovernanceRequest {
    <#
    .SYNOPSIS
        Nimmt im Member einen offenen Governance Request an (PATCH status = accepted).
    .DESCRIPTION
        PATCH /directory/tenantGovernance/governanceRequests/{id} (v1.0) mit status = accepted; nur der Governed Tenant
        darf annehmen. Die Funktion unterstützt ShouldProcess mit ConfirmImpact High: Ein gewöhnlicher Lauf fragt je
        Request nach, mit -Confirm:$false entfällt die Rückfrage, und unter -WhatIf wird nichts gesendet. Die Antwort
        zeigt den neuen Status nicht verlässlich; ob die Beziehung entsteht, prüft Confirm-AcceptedRelationship im
        Master. Der Aufruf gehört in die Member-Sitzung.
    .PARAMETER RequestId
        ID des Requests (aus der Antwort auf das Anlegen).
    .PARAMETER Target
        Text für die Rückfrage: Member und Template des Requests.
    .OUTPUTS
        'Accepted' (PATCH gesendet) oder 'Declined' (Rückfrage verneint oder -WhatIf; nichts gesendet).
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)]
        [string] $RequestId,

        [Parameter(Mandatory)]
        [string] $Target
    )

    Assert-SessionKind -Kind Member -Operation 'Approve-GovernanceRequest'

    if ($RequestId -notmatch $script:SafeIdPattern) {
        throw "Ungültige Request-ID: $RequestId"
    }

    if (-not $PSCmdlet.ShouldProcess($Target, "Governance-Request $RequestId annehmen (PATCH status = accepted)")) {
        return 'Declined'
    }

    $uri = '{0}/{1}' -f $script:RequestsEndpoint, $RequestId
    $null = Invoke-Graph -Method PATCH -Uri $uri -Body ([ordered]@{ status = 'accepted' })

    return 'Accepted'
}

function Find-ActiveRelationship {
    <#
    .SYNOPSIS
        Sucht in einer Liste von Beziehungen die aktive Beziehung zu einem Template, bei Bedarf mit einer Version.
    .DESCRIPTION
        Rein rechnerisch, ohne Graph-Aufruf. Es zählen nur Beziehungen, die Test-ManagedRelationship bestehen (status
        active, nicht addOnTenant, nicht das Systemtemplate default), mit policySnapshot.policyId gleich -PolicyId.
        Ist -ExpectedVersion gesetzt, muss auch policySnapshot.version als Zahl gleich sein; $null verzichtet auf die
        Prüfung der Version.
    .OUTPUTS
        Die erste passende Beziehung oder $null.
    #>
    param(
        [object[]] $Relationship = @(),

        [Parameter(Mandatory)]
        [string] $PolicyId,

        [AllowNull()]
        [object] $ExpectedVersion = $null
    )

    foreach ($candidate in @($Relationship)) {
        if ($null -eq $candidate -or -not (Test-ManagedRelationship -Relationship $candidate)) {
            continue
        }

        $policy = Get-RelationshipPolicy -Relationship $candidate

        if (-not [string]::Equals($policy.PolicyId, $PolicyId, [System.StringComparison]::OrdinalIgnoreCase)) {
            continue
        }

        if ($null -ne $ExpectedVersion -and -not (Test-VersionEqual -Left $policy.Version -Right $ExpectedVersion)) {
            continue
        }

        return $candidate
    }

    return $null
}

function Get-ReconciliationPlan {
    <#
    .SYNOPSIS
        Ordnet die verwalteten Templates eines Members den aktiven Beziehungen und offenen Requests zu (ohne Aufruf).
    .DESCRIPTION
        Rein rechnerisch: Die Funktion liest nichts und sendet nichts. Eine Beziehung zählt nur, wenn sie
        Test-ManagedRelationship besteht (status active, nicht addOnTenant, nicht das Systemtemplate default); sie
        gehört zu einem Template, wenn policySnapshot.policyId der Template-ID gleicht. Versionen werden als ganze
        Zahlen verglichen.

        Je verwaltetem Template gilt:
          Current         Eine aktive Beziehung mit der Version des Templates besteht.
          Stale           Es besteht eine aktive Beziehung, aber keine mit der Version des Templates (auch wenn eine
                          der beiden Versionen nicht lesbar ist). Ein neuer Request ist nötig.
          Missing         Es besteht keine aktive Beziehung. Ein Request ist nötig.
          PendingRequest  Für ein Template, das sonst Missing oder Stale wäre, liegt schon ein offener Request vor; es
                          wird kein weiterer angelegt.
        Nur gemeldet und zum Beenden angeboten (Get-TerminationCandidate; nie erneuert):
          Orphan          Eine Beziehung, deren policyId zu keinem Template des Masters passt.
          Empty           Eine Beziehung, deren verwaltetes Template jetzt weder Rollenzuweisungen noch Anwendungen
                          hat. Sie wird nicht erneuert und weder als Current noch als Stale gezählt.
        Nur gemeldet, nie bearbeitet:
          OtherGroup      Eine Beziehung, deren Template existiert, aber nicht zu den verwalteten Templates dieser
                          Tenant-Gruppe gehört (andere Gruppe oder nicht verwalteter Name).
        EmptyTemplate sind leere Templates ohne Beziehung: Ein Request würde nur eine leere Beziehung anlegen, daher
        wird keiner angelegt. Work enthält je Template, für das ein Request anzulegen ist, Template, Kind (Missing
        oder Stale) und Relationship (bei Stale die vorhandene Beziehung), in der Reihenfolge der Templates.
    .PARAMETER Template
        Die verwalteten Templates der Tenant-Gruppe (Get-ManagedTemplate).
    .PARAMETER KnownTemplate
        Alle Templates des Masters mit Id (auch die anderer Gruppen und default); sie trennen Orphan von OtherGroup.
    .PARAMETER Relationship
        Die Beziehungen des Members aus Microsoft Graph (alle Status).
    .PARAMETER Request
        Die offenen Requests des Members (Get-GovernanceRequest -PendingOnly).
    #>
    param(
        [object[]] $Template = @(),

        [object[]] $KnownTemplate = @(),

        [object[]] $Relationship = @(),

        [object[]] $Request = @()
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $managedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $knownIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $missing = [System.Collections.Generic.List[object]]::new()
    $stale = [System.Collections.Generic.List[object]]::new()
    $current = [System.Collections.Generic.List[object]]::new()
    $pending = [System.Collections.Generic.List[object]]::new()
    $orphan = [System.Collections.Generic.List[object]]::new()
    $empty = [System.Collections.Generic.List[object]]::new()
    $otherGroup = [System.Collections.Generic.List[object]]::new()
    $emptyTemplate = [System.Collections.Generic.List[object]]::new()
    $work = [System.Collections.Generic.List[object]]::new()
    $active = [System.Collections.Generic.List[object]]::new()

    foreach ($entry in @($Template)) {
        if ($null -ne $entry) {
            [void] $managedIds.Add([string] $entry.Id)
            [void] $knownIds.Add([string] $entry.Id)
        }
    }

    foreach ($entry in @($KnownTemplate)) {
        if ($null -ne $entry) {
            [void] $knownIds.Add([string] $entry.Id)
        }
    }

    foreach ($entry in @($Relationship)) {
        if ($null -eq $entry -or -not (Test-ManagedRelationship -Relationship $entry)) {
            continue
        }

        $policy = Get-RelationshipPolicy -Relationship $entry
        $active.Add([pscustomobject]@{ Relationship = $entry; PolicyId = $policy.PolicyId; Version = $policy.Version })
    }

    foreach ($wrapper in $active) {
        if ($managedIds.Contains($wrapper.PolicyId)) {
            continue
        }

        if ($knownIds.Contains($wrapper.PolicyId)) {
            $otherGroup.Add($wrapper.Relationship)
        }
        else {
            $orphan.Add($wrapper.Relationship)
        }
    }

    foreach ($managedTemplate in @($Template)) {
        if ($null -eq $managedTemplate) {
            continue
        }

        $templateId = [string] $managedTemplate.Id
        $matching = @($active | Where-Object { [string]::Equals($_.PolicyId, $templateId, $comparison) })
        $isEmpty = ([int] $managedTemplate.RoleCount -eq 0) -and ([int] $managedTemplate.ApplicationCount -eq 0)
        $kind = 'Missing'
        $existing = $null

        if ($matching.Count -gt 0) {
            if ($isEmpty) {
                foreach ($match in $matching) {
                    $empty.Add([pscustomobject]@{ Template = $managedTemplate; Relationship = $match.Relationship })
                }
                continue
            }

            $upToDate = @($matching | Where-Object { Test-VersionEqual -Left $_.Version -Right $managedTemplate.Version })

            if ($upToDate.Count -gt 0) {
                $current.Add([pscustomobject]@{ Template = $managedTemplate; Relationship = $upToDate[0].Relationship })
                continue
            }

            $kind = 'Stale'
            $existing = $matching[0].Relationship
        }
        elseif ($isEmpty) {
            $emptyTemplate.Add($managedTemplate)
            continue
        }

        $openRequest = @(
            $Request | Where-Object {
                $null -ne $_ -and [string]::Equals([string] $_.PolicyId, $templateId, $comparison)
            }
        )

        if ($openRequest.Count -gt 0) {
            $pending.Add([pscustomobject]@{ Template = $managedTemplate; Request = $openRequest[0] })
            continue
        }

        if ($kind -eq 'Stale') {
            $stale.Add([pscustomobject]@{ Template = $managedTemplate; Relationship = $existing })
        }
        else {
            $missing.Add($managedTemplate)
        }

        $work.Add([pscustomobject]@{ Template = $managedTemplate; Kind = $kind; Relationship = $existing })
    }

    return [pscustomobject]@{
        Missing        = $missing.ToArray()
        Stale          = $stale.ToArray()
        Current        = $current.ToArray()
        PendingRequest = $pending.ToArray()
        Orphan         = $orphan.ToArray()
        Empty          = $empty.ToArray()
        OtherGroup     = $otherGroup.ToArray()
        EmptyTemplate  = $emptyTemplate.ToArray()
        Work           = $work.ToArray()
    }
}

function Write-ReconciliationReport {
    <#
    .SYNOPSIS
        Gibt den Abgleich eines Members aus; verwaiste und leere Beziehungen erscheinen als WARNING.
    .DESCRIPTION
        Eine Zeile mit den Zählwerten und je Template und Beziehung eine Zeile. Orphan und Empty sind Warnungen
        (Konsole und, falls gesetzt, -LogPath). In dieser Phase wird keine Frage gestellt und keine Antwort gesammelt;
        kommen Beziehungen zum Beenden in Frage, geschieht Rückfrage und Entscheidung erst zuletzt in der Phase BEENDEN.
        OtherGroup erscheint ohne Warnung, denn Beziehungen zu Templates anderer Gruppen sind kein Befund und werden nie
        beendet.
    .PARAMETER Reconciliation
        Das Ergebnis von Get-ReconciliationPlan.
    .PARAMETER TemplatesLoaded
        Gibt an, ob der Master eine Template-Liste geliefert hat; ohne sie wird nichts zum Beenden angeboten.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [Parameter(Mandatory)]
        [object] $Reconciliation,

        [bool] $TemplatesLoaded = $false
    )

    $summary = (
        "Missing $(@($Reconciliation.Missing).Count), Stale $(@($Reconciliation.Stale).Count), " +
        "Current $(@($Reconciliation.Current).Count), PendingRequest $(@($Reconciliation.PendingRequest).Count), " +
        "Orphan $(@($Reconciliation.Orphan).Count), Empty $(@($Reconciliation.Empty).Count), " +
        "OtherGroup $(@($Reconciliation.OtherGroup).Count)"
    )
    Write-Log -Symbol Info -Message "Abgleich für ${Member}: $summary."

    foreach ($entry in @($Reconciliation.Missing)) {
        Write-Log -Symbol Info -Indent 2 -Message (
            "${Member}: Template '$($entry.DisplayName)' (Version $(Get-VersionText -Value $entry.Version)): keine aktive " +
            'Beziehung (Missing); ein Request wird angelegt.'
        )
    }

    foreach ($entry in @($Reconciliation.Stale)) {
        $actual = (Get-RelationshipPolicy -Relationship $entry.Relationship).Version
        Write-Log -Symbol Info -Indent 2 -Message (
            "${Member}: Template '$($entry.Template.DisplayName)': Die Beziehung hat die Version " +
            "$(Get-VersionText -Value $actual), das Template die Version $(Get-VersionText -Value $entry.Template.Version) " +
            '(Stale); ein neuer Request wird angelegt.'
        )
    }

    foreach ($entry in @($Reconciliation.Current)) {
        Write-Log -Symbol Done -Indent 2 -Message (
            "${Member}: Template '$($entry.Template.DisplayName)': Die Beziehung ist aktuell (Current, Version " +
            "$(Get-VersionText -Value $entry.Template.Version))."
        )
    }

    foreach ($entry in @($Reconciliation.PendingRequest)) {
        Write-Log -Symbol Info -Indent 2 -Message (
            "${Member}: Template '$($entry.Template.DisplayName)': Ein offener Request besteht bereits (PendingRequest, " +
            "ID $($entry.Request.Id)); es wird kein weiterer angelegt."
        )
    }

    foreach ($entry in @($Reconciliation.EmptyTemplate)) {
        Write-Log -Symbol Info -Indent 2 -Message (
            "${Member}: Template '$($entry.DisplayName)' hat weder Rollenzuweisungen noch Anwendungen und keine " +
            'Beziehung; es wird kein Request angelegt.'
        )
    }

    foreach ($entry in @($Reconciliation.Orphan)) {
        $policy = Get-RelationshipPolicy -Relationship $entry
        $relationshipId = [string] (Get-SafeProperty -InputObject $entry -Name 'id')
        $note = if ($TemplatesLoaded -and (Test-TerminationEligible -Relationship $entry)) {
            'Sie kommt in der Phase BEENDEN zum Beenden in Frage.'
        }
        else {
            'Sie wird nicht beendet.'
        }
        Write-Log -Level WARN -Indent 2 -Message (
            "${Member}: Verwaiste Beziehung $relationshipId (Orphan): Zu ihrer Template-ID '$($policy.PolicyId)' " +
            "gibt es im Master kein Template. $note"
        )
    }

    foreach ($entry in @($Reconciliation.Empty)) {
        $relationshipId = [string] (Get-SafeProperty -InputObject $entry.Relationship -Name 'id')
        $note = if ($TemplatesLoaded -and (Test-TerminationEligible -Relationship $entry.Relationship)) {
            'Sie kommt in der Phase BEENDEN zum Beenden in Frage.'
        }
        else {
            'Sie wird nicht beendet.'
        }
        Write-Log -Level WARN -Indent 2 -Message (
            "${Member}: Leere Beziehung $relationshipId (Empty): Das Template '$($entry.Template.DisplayName)' hat " +
            "weder Rollenzuweisungen noch Anwendungen. $note Sie wird nicht erneuert."
        )
    }

    foreach ($entry in @($Reconciliation.OtherGroup)) {
        $policy = Get-RelationshipPolicy -Relationship $entry
        $relationshipId = [string] (Get-SafeProperty -InputObject $entry -Name 'id')
        Write-Log -Symbol Info -Indent 2 -Message (
            "${Member}: Die Beziehung $relationshipId gehört zum Template '$($policy.PolicyId)', das nicht zu den " +
            'verwalteten Templates dieser Tenant-Gruppe zählt (OtherGroup); sie wird ignoriert.'
        )
    }
}

function Get-SnapshotAssignment {
    <#
    .SYNOPSIS
        Liest aus dem Snapshot eines Requests je Rollenzuweisung die Rollennamen und die Gruppe (Anzeigename und ID).
    .DESCRIPTION
        Rein rechnerisch. Den Anzeigenamen der Gruppe liefert groupDisplayName der Rollenzuweisung, sonst displayName des
        Objekts group; die ID steht in group.id. Fehlt ein Feld, bleibt es leer. Ein Rollenname, der fehlt, wird durch die
        Rollen-ID ersetzt. Aufruf immer mit @(...).
    .OUTPUTS
        Je Rollenzuweisung ein PSCustomObject mit RoleNames, GroupName und GroupId.
    #>
    param(
        [AllowNull()]
        [object] $Snapshot
    )

    foreach ($roleAssignment in @(Get-SafeArray -InputObject $Snapshot -Name 'delegatedAdministrationRoleAssignments')) {
        $group = Get-SafeProperty -InputObject $roleAssignment -Name 'group'
        $roleNames = @(
            foreach ($role in @(Get-SafeArray -InputObject $roleAssignment -Name 'roleTemplates')) {
                $roleName = [string] (Get-SafeProperty -InputObject $role -Name 'name')

                if ($roleName) { $roleName } else { [string] (Get-SafeProperty -InputObject $role -Name 'id') }
            }
        )
        $groupName = ([string] (Get-SafeProperty -InputObject $roleAssignment -Name 'groupDisplayName')).Trim()

        if (-not $groupName) {
            $groupName = ([string] (Get-SafeProperty -InputObject $group -Name 'displayName')).Trim()
        }

        [pscustomobject]@{
            RoleNames = $roleNames
            GroupName = $groupName
            GroupId   = ([string] (Get-SafeProperty -InputObject $group -Name 'id')).Trim()
        }
    }
}

function Get-SnapshotGroupText {
    <#
    .SYNOPSIS
        Nennt die Gruppe einer Rollenzuweisung: Anzeigename (und ID), nur die ID oder "(unbekannt)", nie eine leere Zeichenfolge.
    .PARAMETER Assignment
        Ein Eintrag von Get-SnapshotAssignment.
    .PARAMETER NameOnly
        Nur der Anzeigename (sonst die ID oder "(unbekannt)"); für die Konsole.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Assignment,

        [switch] $NameOnly
    )

    if ($Assignment.GroupName -and ($NameOnly -or -not $Assignment.GroupId)) {
        return [string] $Assignment.GroupName
    }

    if ($Assignment.GroupName) {
        return "$($Assignment.GroupName) ($($Assignment.GroupId))"
    }

    if ($Assignment.GroupId) {
        return [string] $Assignment.GroupId
    }

    return '(unbekannt)'
}

function Get-RequestBoxRow {
    <#
    .SYNOPSIS
        Baut die Zeilen des Rahmens vor der Annahme: Template mit Version, je Rollenzuweisung Rolle und Gruppe, Anwendungen und Wirkung.
    .DESCRIPTION
        Rein rechnerisch. Je Rollenzuweisung steht eine Zeile "Rolle: <Rollen> · Gruppe <Anzeigename>"; fehlt der Name der
        Gruppe, steht ihre ID, sonst "(unbekannt)", nie eine leere Gruppe. Die letzte Zeile sagt, was die Annahme bewirkt: Sie
        gewährt dem Master die genannten Rollen im Member-Tenant.
    .OUTPUTS
        Je Zeile ein PSCustomObject mit Label, Text und Color. Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [Parameter(Mandatory)]
        [object] $Request,

        [Parameter(Mandatory)]
        [object] $Template
    )

    $dot = $script:ConsoleDot
    $assignments = @(Get-SnapshotAssignment -Snapshot $Request.Snapshot)
    $rows = [System.Collections.Generic.List[object]]::new()
    $rows.Add([pscustomobject]@{
            Label = 'Template'
            Text  = "$($Template.DisplayName) $dot Version $(Get-VersionText -Value $Request.Version)"
            Color = ''
        })

    foreach ($assignment in $assignments) {
        $groupText = Get-SnapshotGroupText -Assignment $assignment -NameOnly
        $rows.Add([pscustomobject]@{
                Label = 'Rolle'
                Text  = "$(@($assignment.RoleNames) -join ', ') $dot Gruppe $groupText"
                Color = ''
            })
    }

    foreach ($application in @(Get-SafeArray -InputObject $Request.Snapshot -Name 'multiTenantApplicationsToProvision')) {
        $rows.Add([pscustomobject]@{
                Label = 'Anwendung'
                Text  = "$([string] (Get-SafeProperty -InputObject $application -Name 'displayName')) ($([string] (Get-SafeProperty -InputObject $application -Name 'appId')))"
                Color = ''
            })
    }

    if ($assignments.Count -gt 0) {
        $rows.Add([pscustomobject]@{
                Label = 'Wirkung'
                Text  = "Die Annahme gewährt dem Master diese Rollen im Member-Tenant ${Member}."
                Color = 'Yellow'
            })
    }
    else {
        $rows.Add([pscustomobject]@{
                Label = 'Wirkung'
                Text  = "Das Template nennt keine Rolle; die Annahme gewährt dem Master keine Rolle im Member-Tenant ${Member}."
                Color = ''
            })
    }

    return $rows.ToArray()
}

function Write-RequestSnapshot {
    <#
    .SYNOPSIS
        Gibt vor der Annahme eine Zusammenfassung des Snapshots eines Requests aus: Template, Rollen, Anwendungen.
    .DESCRIPTION
        Der Snapshot ist der Inhalt, den der Member mit der Annahme übernimmt. Auf der Konsole steht er in einem Rahmen
        (Template mit Version, je Rollenzuweisung Gruppe und Rolle, Anwendungen und eine Zeile zur Wirkung: Die Annahme
        gewährt dem Master diese Rollen im Member-Tenant); danach folgt die Rückfrage von Approve-GovernanceRequest. Die
        Logdatei bekommt Klartextzeilen ohne Rahmen: die Zeile des Snapshots und je Rollenzuweisung und Anwendung eine
        Detailzeile. Je Rollenzuweisung nennt die Zeile die Gruppe mit Anzeigename (und ID); fehlt der Name, steht die ID,
        sonst "(unbekannt)", nie eine leere Gruppe. Der Templatename stammt aus dem Template, aus dem der Request angelegt
        wurde; der Snapshot trägt keinen Namen.
    .PARAMETER Counter
        Optional. Der Zähler im Titel des Rahmens, etwa "Template 1 von 3".
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [Parameter(Mandatory)]
        [object] $Request,

        [Parameter(Mandatory)]
        [object] $Template,

        [string] $Counter = ''
    )

    $style = Get-ConsoleStyle
    $boxTitle = if ($Counter) { "Annahme $($script:ConsoleDot) $Counter" } else { 'Annahme' }
    $boxParameters = @{
        Title   = $boxTitle
        Row     = @(Get-RequestBoxRow -Member $Member -Request $Request -Template $Template)
        Style   = $style
        Padding = 2 + 2 * 2
    }
    $box = Get-ConsoleBox @boxParameters

    # Die Meldung steht in der Logdatei; auf der Konsole zeigt der Rahmen den ganzen Snapshot.
    Write-Log -ConsoleLine $box.Segment -Message (
        "Snapshot des Requests $($Request.Id) für ${Member}: Template '$($Template.DisplayName)' (Version " +
        "$(Get-VersionText -Value $Request.Version)), Rollenzuweisungen: $($Request.RoleCount), " +
        "Anwendungen: $($Request.ApplicationCount)."
    )

    foreach ($assignment in @(Get-SnapshotAssignment -Snapshot $Request.Snapshot)) {
        Write-Log -Detail -Message (
            "  Rollenzuweisung: Gruppe $(Get-SnapshotGroupText -Assignment $assignment): " +
            (@($assignment.RoleNames) -join ', ')
        )
    }

    foreach ($application in @(Get-SafeArray -InputObject $Request.Snapshot -Name 'multiTenantApplicationsToProvision')) {
        Write-Log -Detail -Message (
            "  Anwendung: $([string] (Get-SafeProperty -InputObject $application -Name 'displayName')) " +
            "($([string] (Get-SafeProperty -InputObject $application -Name 'appId')))"
        )
    }
}

function Wait-GovernanceCondition {
    <#
    .SYNOPSIS
        Wiederholt eine Prüfung mit Backoff, bis sie erfüllt ist oder -TimeoutSeconds abgelaufen sind.
    .DESCRIPTION
        Für die Propagation: Ein neuer Request erscheint im Member und eine neue Beziehung im Master erst nach einer
        Verzögerung. Der Skriptblock liefert $true, wenn die Bedingung erfüllt ist. Die Wartezeit wächst von 2 über 4,
        8 und 16 auf höchstens 30 Sekunden. Als verstrichene Zeit gilt der größere Wert aus Uhrzeit und Summe der
        Wartezeiten; bei -TimeoutSeconds 0 erfolgt genau eine Prüfung. Eine Ausnahme des Skriptblocks (etwa ein
        Graph-Fehler) beendet das Warten und geht an den Aufrufer.
    .PARAMETER Condition
        Skriptblock, der $true liefert, sobald die Bedingung erfüllt ist.
    .PARAMETER Description
        Text für die Meldung vor jeder Wartezeit.
    .OUTPUTS
        PSCustomObject mit Met, Attempts und WaitedSeconds.
    #>
    param(
        [Parameter(Mandatory)]
        [scriptblock] $Condition,

        [Parameter(Mandatory)]
        [string] $Description,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $waited = 0
    $delay = 2
    $attempt = 0

    while ($true) {
        $attempt++
        $outputs = @(& $Condition)
        $met = ($outputs.Count -gt 0) -and [bool] $outputs[$outputs.Count - 1]

        if ($met) {
            return [pscustomobject]@{ Met = $true; Attempts = $attempt; WaitedSeconds = $waited }
        }

        $remaining = $TimeoutSeconds - [Math]::Max($stopwatch.Elapsed.TotalSeconds, $waited)

        if ($remaining -le 0) {
            return [pscustomobject]@{ Met = $false; Attempts = $attempt; WaitedSeconds = $waited }
        }

        $pause = [int] [Math]::Min($delay, [Math]::Ceiling($remaining))
        Write-Log -Message "${Description}. Versuch $attempt, erneuter Versuch in $pause Sekunden."
        Start-Sleep -Seconds $pause
        $waited += $pause
        $delay = [Math]::Min(30, $delay * 2)
    }
}

function Invoke-RequestCreation {
    <#
    .SYNOPSIS
        Legt im Master die Requests für die Templates an, die fehlen oder veraltet sind (Missing, Stale).
    .DESCRIPTION
        Der Aufruf gehört in die Master-Sitzung. Die Requests entstehen nacheinander (New-GovernanceRequest: v1.0, bei
        einem Fehler einmal beta). Der erste Fehler beendet die Schleife, denn weitere Aufrufe würden mit hoher
        Wahrscheinlichkeit ebenfalls scheitern und könnten den Schutzschalter der Engine öffnen; die übrigen Templates
        bleiben unbearbeitet und erscheinen als Problem.

        Lehnt Microsoft Graph einen Request ab, weil schon eine aktive Beziehung zum Template besteht, liest die
        Funktion die Beziehungen frisch. Besteht eine aktive Beziehung zum Template, zählt es als Current (eine veraltete
        Beziehung wird dabei gewarnt, denn sie lässt sich auf diesem Weg nicht erneuern); sonst ist es ein Problem.
    .PARAMETER Work
        Die Einträge Work aus Get-ReconciliationPlan (Template und Kind).
    .OUTPUTS
        PSCustomObject mit Sent (die angelegten Requests: Template, Kind, RequestId, Request, Api), Current (Anzahl der
        Ablehnungen, die als Current gelten) und Problems (Meldungen).
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Work,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MemberFqdn
    )

    Assert-SessionKind -Kind Master -Operation 'Invoke-RequestCreation'

    $sent = [System.Collections.Generic.List[object]]::new()
    $problems = [System.Collections.Generic.List[string]]::new()
    $currentCount = 0
    $position = 0

    foreach ($item in $Work) {
        $position++
        $name = [string] $item.Template.DisplayName
        $versionText = Get-VersionText -Value $item.Template.Version
        $counter = "Template $position von $(@($Work).Count)"
        Write-Log -Symbol Action -Indent 2 -Counter $counter -Message "${MemberFqdn}: Lege den Request für das Template '$name' (Version $versionText, $($item.Kind)) an."

        try {
            $attempt = New-GovernanceRequest -GovernedTenantId $MemberTenantId -TemplateId ([string] $item.Template.Id)
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
            $problems.Add("Der Request für das Template '$name' konnte nicht angelegt werden: $failure")
            break
        }

        if (-not $attempt.Refused) {
            Write-Log -Symbol Done -Indent 2 -Message "${MemberFqdn}: Request $($attempt.Request.Id) für '$name' angelegt (API $($attempt.Api))."
            $sent.Add([pscustomobject]@{
                    Template  = $item.Template
                    Kind      = [string] $item.Kind
                    RequestId = [string] $attempt.Request.Id
                    Request   = $attempt.Request
                    Api       = [string] $attempt.Api
                })
            continue
        }

        # Abgelehnt, weil schon eine aktive Beziehung bestehen soll: frisch lesen und das bestätigen.
        try {
            $relationshipParameters = @{
                GovernedTenantId  = $MemberTenantId
                GoverningTenantId = $MasterTenantId
            }
            $relationships = @(Get-GovernanceRelationship @relationshipParameters)
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
            $problems.Add(
                "Der Request für das Template '$name' wurde abgelehnt ($($attempt.Message)); die Beziehungen konnten " +
                "zur Prüfung nicht gelesen werden: $failure"
            )
            break
        }

        if ($null -eq (Find-ActiveRelationship -Relationship $relationships -PolicyId ([string] $item.Template.Id))) {
            $problems.Add(
                "Der Request für das Template '$name' wurde abgelehnt ($($attempt.Message)), aber es besteht keine " +
                'aktive Beziehung zu diesem Template.'
            )
            break
        }

        $currentCount++

        if ($item.Kind -eq 'Stale') {
            Write-Log -Level WARN -Indent 2 -Message (
                "${MemberFqdn}: Das Template '$name' ist veraltet, doch Microsoft Graph lehnt den Request ab, weil bereits " +
                'eine aktive Beziehung besteht. Sie zählt als Current; eine Erneuerung ist so nicht möglich (' +
                "Terminierung gehört nicht zu diesem Lauf). Meldung: $($attempt.Message)"
            )
        }
        else {
            Write-Log -Indent 2 -Message (
                "${MemberFqdn}: Für das Template '$name' besteht bereits eine aktive Beziehung (Request abgelehnt); " +
                'sie zählt als Current.'
            )
        }
    }

    $notProcessed = @($Work).Count - $position

    if ($problems.Count -gt 0 -and $notProcessed -gt 0) {
        $problems.Add("Die übrigen $notProcessed Template(s) wurden nicht bearbeitet.")
    }

    return [pscustomobject]@{
        Sent     = $sent.ToArray()
        Current  = $currentCount
        Problems = $problems.ToArray()
    }
}

function Invoke-RequestAcceptance {
    <#
    .SYNOPSIS
        Nimmt im Member die angelegten Requests an: warten, bis sie sichtbar sind, zuordnen, anzeigen, annehmen.
    .DESCRIPTION
        Der Aufruf gehört in die Member-Sitzung. Die Funktion listet die offenen Requests des Members (Backoff 2, 4, 8,
        16, danach 30 Sekunden, bis alle angelegten sichtbar sind), ordnet jeden angelegten Request über die ID aus der
        Antwort auf das Anlegen und über die policyId dem Template zu, zeigt den Snapshot (Write-RequestSnapshot) und
        nimmt ihn mit Approve-GovernanceRequest an (ShouldProcess, ConfirmImpact High). Nie angenommen wird ein
        Request, der nicht sichtbar ist oder zu einem anderen Template gehört. Weicht die Version des Snapshots von der
        des Templates ab (das Template hat sich zwischenzeitlich geändert), wird gewarnt und der Snapshot gilt als
        erwartete Version. Ein Fehler beim Annehmen beendet die Schleife; die übrigen Requests bleiben offen. Eine
        verneinte Rückfrage lässt nur diesen Request offen.
    .PARAMETER Sent
        Die angelegten Requests (Sent aus Invoke-RequestCreation).
    .OUTPUTS
        PSCustomObject mit Accepted (Template, Kind, RequestId, ExpectedVersion), Pending (Anzahl der Requests, die
        offen bleiben) und Problems (Meldungen).
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Sent,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Member -Operation 'Invoke-RequestAcceptance'

    $accepted = [System.Collections.Generic.List[object]]::new()
    $problems = [System.Collections.Generic.List[string]]::new()
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $pendingCount = 0
    $visible = @{}

    try {
        $waitParameters = @{
            Description    = 'Die angelegten Requests sind im Member noch nicht sichtbar (Propagation)'
            TimeoutSeconds = $TimeoutSeconds
            Condition      = {
                $openNow = @(
                    Get-GovernanceRequest -Kind Member -GoverningTenantId $MasterTenantId -GovernedTenantId $MemberTenantId -PendingOnly
                )

                foreach ($entry in $Sent) {
                    foreach ($candidate in $openNow) {
                        if ($candidate.Id -eq $entry.RequestId) {
                            $visible[$entry.RequestId] = $candidate
                        }
                    }
                }

                return ($visible.Count -ge @($Sent).Count)
            }
        }
        $null = Wait-GovernanceCondition @waitParameters
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MemberForbiddenMessage
        $problems.Add("Die offenen Requests konnten im Member nicht gelesen werden: $failure Es wurde nichts angenommen.")

        return [pscustomobject]@{
            Accepted = @()
            Pending  = @($Sent).Count
            Problems = $problems.ToArray()
        }
    }

    $position = 0

    foreach ($entry in $Sent) {
        $position++
        $name = [string] $entry.Template.DisplayName

        if (-not $visible.ContainsKey($entry.RequestId)) {
            $pendingCount++
            $problems.Add(
                "Der Request $($entry.RequestId) für '$name' ist im Member nach $TimeoutSeconds Sekunden nicht sichtbar " +
                '(Propagation-Timeout); er wurde nicht angenommen und bleibt offen.'
            )
            continue
        }

        $request = $visible[$entry.RequestId]

        if (-not [string]::Equals([string] $request.PolicyId, [string] $entry.Template.Id, $comparison)) {
            $pendingCount++
            $problems.Add(
                "Der Request $($entry.RequestId) gehört zum Template '$($request.PolicyId)' statt zu '$name' " +
                "($($entry.Template.Id)); er wurde nicht angenommen und bleibt offen."
            )
            continue
        }

        $expectedVersion = $entry.Template.Version

        if ($null -ne $request.Version) {
            if ($null -ne $expectedVersion -and $request.Version -ne $expectedVersion) {
                Write-Log -Level WARN -Indent 2 -Message (
                    "${MemberFqdn}: Der Snapshot des Requests für '$name' hat die Version $($request.Version), das Template " +
                    "bei der Ermittlung die Version $expectedVersion (zwischenzeitlich geändert?). Maßgeblich ist der Snapshot."
                )
            }

            $expectedVersion = $request.Version
        }

        Write-RequestSnapshot -Member $MemberFqdn -Request $request -Template $entry.Template -Counter "Template $position von $(@($Sent).Count)"

        try {
            $outcome = Approve-GovernanceRequest -RequestId ([string] $request.Id) -Target "${MemberFqdn}: Template '$name'"
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MemberForbiddenMessage
            $unaccepted = @($Sent).Count - $position + 1
            $pendingCount += $unaccepted
            $problems.Add(
                "Der Request für '$name' konnte nicht angenommen werden: $failure Die Annahme wurde abgebrochen; " +
                "$unaccepted Request(s) bleiben offen."
            )
            break
        }

        if ($outcome -eq 'Accepted') {
            Write-Log -Symbol Done -Indent 2 -Message "${MemberFqdn}: Request $($request.Id) für '$name' angenommen."
            $accepted.Add([pscustomobject]@{
                    Template        = $entry.Template
                    Kind            = [string] $entry.Kind
                    RequestId       = [string] $entry.RequestId
                    ExpectedVersion = $expectedVersion
                })
        }
        else {
            $pendingCount++
            $problems.Add(
                "Die Annahme des Requests für '$name' wurde nicht bestätigt (Rückfrage verneint); der Request bleibt offen."
            )
        }
    }

    return [pscustomobject]@{
        Accepted = $accepted.ToArray()
        Pending  = $pendingCount
        Problems = $problems.ToArray()
    }
}

function Confirm-AcceptedRelationship {
    <#
    .SYNOPSIS
        Prüft im Master, ob zu den angenommenen Requests aktive Beziehungen mit der erwarteten Version entstanden sind.
    .DESCRIPTION
        Der Aufruf gehört in die Master-Sitzung. Die Funktion liest die Beziehungen des Members mit Backoff (2, 4, 8, 16,
        danach 30 Sekunden) bis -TimeoutSeconds, bis zu jedem angenommenen Request eine Beziehung mit status active,
        der erwarteten policyId und der erwarteten Version besteht (Find-ActiveRelationship). Ein Graph-Fehler beim Lesen
        geht an den Aufrufer.
    .PARAMETER Accepted
        Die angenommenen Requests (Accepted aus Invoke-RequestAcceptance).
    .OUTPUTS
        PSCustomObject mit Verified und Unverified (je die Einträge aus -Accepted).
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Accepted,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Master -Operation 'Confirm-AcceptedRelationship'

    $verified = @{}
    $waitParameters = @{
        Description    = 'Die Beziehungen sind im Master noch nicht aktiv (Propagation)'
        TimeoutSeconds = $TimeoutSeconds
        Condition      = {
            $relationships = @(Get-GovernanceRelationship -GovernedTenantId $MemberTenantId -GoverningTenantId $MasterTenantId)

            foreach ($entry in $Accepted) {
                if ($verified.ContainsKey($entry.RequestId)) {
                    continue
                }

                $findParameters = @{
                    Relationship    = $relationships
                    PolicyId        = [string] $entry.Template.Id
                    ExpectedVersion = $entry.ExpectedVersion
                }

                if ($null -ne (Find-ActiveRelationship @findParameters)) {
                    $verified[$entry.RequestId] = $true
                }
            }

            return ($verified.Count -ge @($Accepted).Count)
        }
    }
    $null = Wait-GovernanceCondition @waitParameters

    return [pscustomobject]@{
        Verified   = @($Accepted | Where-Object { $verified.ContainsKey($_.RequestId) })
        Unverified = @($Accepted | Where-Object { -not $verified.ContainsKey($_.RequestId) })
    }
}

# ---------------------------------------------------------------------------
# Terminierung verwaister und leerer Beziehungen (Rückfrage, Rolle, PATCH, Prüfung)
# ---------------------------------------------------------------------------

function Test-InteractiveHost {
    <#
    .SYNOPSIS
        Prüft, ob die Sitzung interaktiv ist und eine Rückfrage an der Konsole beantwortet werden kann.
    .DESCRIPTION
        Nicht interaktiv sind: ein Prozess ohne Benutzeroberfläche, ein Start mit -NonInteractive und (bei der Konsole)
        umgeleitete Eingabe. Im Zweifel lautet die Antwort nein: Ohne ausdrückliches Ja wird nichts beendet.
        Die Parameter haben die Werte der laufenden Sitzung als Vorgabe; sie bestehen nur, damit die Erkennung ohne
        eigenen Prozess geprüft werden kann.
    #>
    param(
        [bool] $UserInteractive = [Environment]::UserInteractive,

        [string[]] $CommandLineArgument = [Environment]::GetCommandLineArgs(),

        [string] $HostName = $Host.Name,

        [scriptblock] $TestInputRedirected = { [Console]::IsInputRedirected }
    )

    if (-not $UserInteractive) {
        return $false
    }

    foreach ($argument in $CommandLineArgument) {
        if ($argument -match '(?i)^[-/]noni') {
            return $false
        }
    }

    if ($HostName -eq 'ConsoleHost') {
        try {
            if (& $TestInputRedirected) {
                return $false
            }
        }
        catch {
            return $false
        }
    }

    return $true
}

function Get-TerminationPromptMode {
    <#
    .SYNOPSIS
        Bestimmt, ob zum Beenden einer Beziehung nachgefragt wird: Ask, WhatIf, ConfirmOff oder NonInteractive.
    .DESCRIPTION
        Beenden braucht immer ein ausdrückliches Ja des Operators. Deshalb gibt es hier kein ShouldProcess: Dort würde
        -Confirm:$false "ja" heißen. Hier heißt es "nicht nachfragen und nichts beenden".
          WhatIf          Unter -WhatIf wird nur aufgelistet, was gefragt würde.
          ConfirmOff      Mit -Confirm:$false (ConfirmPreference None) wird nicht gefragt und nichts beendet.
          NonInteractive  In einer nicht interaktiven Sitzung wird nicht gefragt und nichts beendet.
          Ask             Es wird je Beziehung nachgefragt (Standard: Nein).
    #>
    if ($WhatIfPreference) {
        return 'WhatIf'
    }

    if ($ConfirmPreference -eq 'None') {
        return 'ConfirmOff'
    }

    if (-not (Test-InteractiveHost)) {
        return 'NonInteractive'
    }

    return 'Ask'
}

function Read-TerminationAnswer {
    <#
    .SYNOPSIS
        Liest an der Konsole die getippte Bestätigung zum Beenden einer Beziehung; Vorgabe und Fehlerfall ergeben leer (Nein).
    .DESCRIPTION
        Zum Beenden muss der Operator die ersten 8 Zeichen der Beziehungs-ID eintippen; es gibt keine Auswahl "Ja, alle".
        Die Funktion liest genau eine Zeile von der Benutzeroberfläche des Hosts ($Host.UI.ReadLine) und ist die einzige
        Stelle, die Eingaben zum Beenden liest, damit Tests sie ersetzen können. Schlägt das Lesen fehl, protokolliert die
        Funktion eine Warnung und liefert eine leere Zeichenfolge (gilt als Nein).
    .PARAMETER RelationshipId
        Die vollständige Beziehungs-ID, zu der gefragt wird.
    .PARAMETER ExpectedInput
        Die erwartete Eingabe (die ersten 8 Zeichen der Beziehungs-ID).
    .PARAMETER Prompt
        Die ausgegebene Eingabeaufforderung.
    .PARAMETER Detail
        Die Detailzeilen, die vor der Frage angezeigt wurden.
    .PARAMETER HostUi
        Optional. Die Benutzeroberfläche, von der gelesen wird (Standard: $Host.UI); nur für Tests.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RelationshipId,

        [Parameter(Mandatory)]
        [string] $ExpectedInput,

        [Parameter(Mandatory)]
        [string] $Prompt,

        [string[]] $Detail = @(),

        [AllowNull()]
        [object] $HostUi = $null
    )

    $null = $RelationshipId, $ExpectedInput, $Prompt, $Detail
    $ui = if ($null -ne $HostUi) { $HostUi } else { $Host.UI }

    try {
        $typed = $ui.ReadLine()
    }
    catch [System.Management.Automation.PipelineStoppedException] {
        throw
    }
    catch {
        Write-Log -Level WARN -Message (
            'Die Rückfrage zum Beenden konnte nicht gelesen werden und gilt als Nein: ' +
            (Protect-SensitiveText -Value $_.Exception.Message)
        )

        return ''
    }

    if ($null -eq $typed) {
        return ''
    }

    return [string] $typed
}

function Test-TerminationConfirmation {
    <#
    .SYNOPSIS
        Prüft die getippte Bestätigung: Nur genau die erwarteten ersten 8 Zeichen der Beziehungs-ID gelten als Ja.
    .DESCRIPTION
        Rein rechnerisch. Jede andere Eingabe, einschließlich einer leeren Zeile, Leerzeichen, "ja" oder eines anderen
        Typs, gilt als Nein (Vorgabe: Nein).
    #>
    param(
        [AllowNull()]
        [object] $TypedInput,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $ExpectedInput
    )

    if ($TypedInput -isnot [string] -or $TypedInput.Length -eq 0) {
        return $false
    }

    return [string]::Equals($TypedInput, $ExpectedInput, [System.StringComparison]::Ordinal)
}

function Get-SnapshotRoleName {
    <#
    .SYNOPSIS
        Liefert die Anzeigenamen der Rollen, die der Snapshot einer Beziehung oder eines Templates den Master-Gruppen gewährt.
    .DESCRIPTION
        Aufruf immer mit @(...). Fehlt der Anzeigename einer Rolle, tritt ihre ID an seine Stelle. Ein fehlender Snapshot
        oder fehlende Felder ergeben nichts.
    #>
    param(
        [AllowNull()]
        [object] $Snapshot
    )

    $names = [System.Collections.Generic.List[string]]::new()

    foreach ($assignment in @(Get-SafeArray -InputObject $Snapshot -Name 'delegatedAdministrationRoleAssignments')) {
        foreach ($roleTemplate in @(Get-SafeArray -InputObject $assignment -Name 'roleTemplates')) {
            $name = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'name')).Trim()

            if (-not $name) {
                $name = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'id')).Trim()
            }

            if ($name -and -not $names.Contains($name)) {
                $names.Add($name)
            }
        }
    }

    return $names.ToArray()
}

function Get-SnapshotApplicationText {
    <#
    .SYNOPSIS
        Liefert die Anwendungen eines Snapshots als Text ("Anzeigename (appId)"). Aufruf immer mit @(...).
    #>
    param(
        [AllowNull()]
        [object] $Snapshot
    )

    $applications = [System.Collections.Generic.List[string]]::new()

    foreach ($application in @(Get-SafeArray -InputObject $Snapshot -Name 'multiTenantApplicationsToProvision')) {
        $displayName = ([string] (Get-SafeProperty -InputObject $application -Name 'displayName')).Trim()
        $appId = ([string] (Get-SafeProperty -InputObject $application -Name 'appId')).Trim()
        $entryText = if ($displayName -and $appId) {
            "$displayName ($appId)"
        }
        elseif ($displayName) {
            $displayName
        }
        else {
            $appId
        }

        if ($entryText -and -not $applications.Contains($entryText)) {
            $applications.Add($entryText)
        }
    }

    return $applications.ToArray()
}

function Test-RelationshipGrantsRole {
    <#
    .SYNOPSIS
        Prüft am Snapshot, ob eine Beziehung eine Rolle gewährt (roleTemplates der Rollenzuweisungen, nach ID oder Name).
    .DESCRIPTION
        Rein rechnerisch. Der Snapshot nennt die Rollen, die der Master seinen Gruppen im Member gewährt; ob das Konto
        Mitglied einer dieser Gruppen ist, sieht das Skript nicht.
    #>
    param(
        [AllowNull()]
        [object] $Relationship,

        [string] $RoleDisplayName = '',

        [string] $RoleDefinitionId = ''
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'

    foreach ($assignment in @(Get-SafeArray -InputObject $snapshot -Name 'delegatedAdministrationRoleAssignments')) {
        foreach ($roleTemplate in @(Get-SafeArray -InputObject $assignment -Name 'roleTemplates')) {
            $templateId = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'id')).Trim()
            $templateName = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'name')).Trim()

            if ($RoleDefinitionId -and [string]::Equals($templateId, $RoleDefinitionId, $comparison)) {
                return $true
            }

            if ($RoleDisplayName -and [string]::Equals($templateName, $RoleDisplayName, $comparison)) {
                return $true
            }
        }
    }

    return $false
}

function Get-SnapshotRoleCoverage {
    <#
    .SYNOPSIS
        Teilt die Rollen im Snapshot einer Beziehung auf: weiterhin über andere aktive Beziehungen gewährt oder entfallen.
    .DESCRIPTION
        Rein rechnerisch und nur anhand der Snapshots (roleTemplates nach ID oder Name, Test-RelationshipGrantsRole); die
        Rollenzuweisungen im Member liest die Funktion nicht. Kept enthält die Rollen, die mindestens eine Beziehung aus
        -RemainingActive ebenfalls gewährt, Dropped die übrigen.
    .PARAMETER FallbackRoleName
        Rollennamen, falls der Snapshot keine roleTemplates liefert (etwa die RoleNames des Kandidaten).
    .OUTPUTS
        PSCustomObject mit Kept und Dropped (je eine Liste von Rollennamen; fehlt der Name, die Rollen-ID).
    #>
    param(
        [AllowNull()]
        [object] $Relationship,

        [object[]] $RemainingActive = @(),

        [string[]] $FallbackRoleName = @()
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $kept = [System.Collections.Generic.List[string]]::new()
    $dropped = [System.Collections.Generic.List[string]]::new()
    $snapshot = Get-SafeProperty -InputObject $Relationship -Name 'policySnapshot'
    $roleEntries = [System.Collections.Generic.List[object]]::new()

    foreach ($assignment in @(Get-SafeArray -InputObject $snapshot -Name 'delegatedAdministrationRoleAssignments')) {
        foreach ($roleTemplate in @(Get-SafeArray -InputObject $assignment -Name 'roleTemplates')) {
            $rName = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'name')).Trim()
            $rId = ([string] (Get-SafeProperty -InputObject $roleTemplate -Name 'id')).Trim()
            $label = if ($rName) { $rName } else { $rId }

            if (-not $label) {
                continue
            }

            if (@($roleEntries | Where-Object { [string]::Equals([string] $_.Label, $label, $comparison) }).Count -eq 0) {
                $roleEntries.Add([pscustomobject]@{ Label = $label; Name = $rName; Id = $rId })
            }
        }
    }

    if ($roleEntries.Count -eq 0) {
        foreach ($rName in @($FallbackRoleName)) {
            if ($rName) {
                $roleEntries.Add([pscustomobject]@{ Label = [string] $rName; Name = [string] $rName; Id = '' })
            }
        }
    }

    foreach ($roleEntry in $roleEntries) {
        $grantedElsewhere = $false

        foreach ($other in @($RemainingActive)) {
            if (Test-RelationshipGrantsRole -Relationship $other -RoleDisplayName ([string] $roleEntry.Name) -RoleDefinitionId ([string] $roleEntry.Id)) {
                $grantedElsewhere = $true
                break
            }
        }

        if ($grantedElsewhere) {
            $kept.Add([string] $roleEntry.Label)
        }
        else {
            $dropped.Add([string] $roleEntry.Label)
        }
    }

    # Die Listen selbst zurückgeben (nicht ausrollen): auch bei genau einer oder keiner Rolle bleibt es eine Liste.
    return [pscustomobject]@{ Kept = $kept; Dropped = $dropped }
}

function Test-TerminationEligible {
    <#
    .SYNOPSIS
        Prüft, ob eine Beziehung überhaupt zum Beenden angeboten werden darf.
    .DESCRIPTION
        Nur status active und createdType approvedByAdmin; nie das Systemtemplate default und nie addOnTenant
        (Test-ManagedRelationship); die Beziehung braucht eine gültige ID und eine lesbare policyId im Snapshot. Eine
        Beziehung ohne policyId gilt nie als "ohne zugehöriges Template".
    #>
    param(
        [AllowNull()]
        [object] $Relationship
    )

    if ($null -eq $Relationship -or -not (Test-ManagedRelationship -Relationship $Relationship)) {
        return $false
    }

    $createdType = [string] (Get-SafeProperty -InputObject $Relationship -Name 'createdType')

    if (-not [string]::Equals($createdType, $script:TerminationCreatedType, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }

    $id = [string] (Get-SafeProperty -InputObject $Relationship -Name 'id')

    if ($id -notmatch $script:SafeIdPattern) {
        return $false
    }

    return -not [string]::IsNullOrWhiteSpace((Get-RelationshipPolicy -Relationship $Relationship).PolicyId)
}

function Get-TerminationCandidate {
    <#
    .SYNOPSIS
        Wählt aus dem Abgleich die Beziehungen, die zum Beenden angeboten werden: Orphan und Empty.
    .DESCRIPTION
        Rein rechnerisch.
          Orphan  Aktive Beziehung, deren policyId zu keinem Template des Masters passt (in keiner Gruppe).
          Empty   Aktive Beziehung, deren verwaltetes Template jetzt weder Rollenzuweisungen noch Anwendungen hat.
        Nie angeboten werden OtherGroup (Template einer anderen Gruppe), das Template default, addOnTenant, jede
        Beziehung, die nicht status active und createdType approvedByAdmin hat, sowie jede Beziehung, die in diesem Lauf
        erneuert oder angelegt wurde (-ExcludeRelationshipId, -ExcludePolicyId). Ohne gelesene Template-Liste
        (-TemplatesLoaded $false) wird nichts angeboten: Eine leere Liste nach einem Lesefehler darf nie jede Beziehung
        zu einer verwaisten machen. Aufruf immer mit @(...).
    .PARAMETER Reconciliation
        Das Ergebnis von Get-ReconciliationPlan.
    .PARAMETER ExcludeRelationshipId
        Beziehungs-IDs, die in diesem Lauf erneuert oder angelegt wurden und nie angeboten werden dürfen.
    .PARAMETER ExcludePolicyId
        Template-IDs (policyId), deren Beziehung in diesem Lauf erneuert oder angelegt wurde und nie angeboten werden darf.
    .OUTPUTS
        Je Kandidat Id, PolicyId, Version, Kind (Orphan oder Empty), TemplateName (bei Orphan leer), CreatedUtc (aus
        creationDateTime der Beziehung; $null, wenn das Feld fehlt), RoleNames, Applications, Relationship und Decision
        (Offered).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Reconciliation,

        [bool] $TemplatesLoaded = $false,

        [string[]] $ExcludeRelationshipId = @(),

        [string[]] $ExcludePolicyId = @()
    )

    if (-not $TemplatesLoaded) {
        return
    }

    $excludedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $excludedPolicies = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($item in @($ExcludeRelationshipId)) {
        if ($item) {
            [void] $excludedIds.Add([string] $item)
        }
    }

    foreach ($item in @($ExcludePolicyId)) {
        if ($item) {
            [void] $excludedPolicies.Add([string] $item)
        }
    }

    $found = [System.Collections.Generic.List[object]]::new()
    $entries = [System.Collections.Generic.List[object]]::new()

    foreach ($relationship in @(Get-SafeArray -InputObject $Reconciliation -Name 'Orphan')) {
        $entries.Add([pscustomobject]@{ Relationship = $relationship; Kind = 'Orphan'; TemplateName = '' })
    }

    foreach ($entry in @(Get-SafeArray -InputObject $Reconciliation -Name 'Empty')) {
        $entries.Add([pscustomobject]@{
                Relationship = $entry.Relationship
                Kind         = 'Empty'
                TemplateName = [string] $entry.Template.DisplayName
            })
    }

    foreach ($entry in $entries) {
        if (-not (Test-TerminationEligible -Relationship $entry.Relationship)) {
            continue
        }

        $id = [string] (Get-SafeProperty -InputObject $entry.Relationship -Name 'id')
        $policy = Get-RelationshipPolicy -Relationship $entry.Relationship

        if ($excludedIds.Contains($id) -or $excludedPolicies.Contains([string] $policy.PolicyId)) {
            continue
        }

        $snapshot = Get-SafeProperty -InputObject $entry.Relationship -Name 'policySnapshot'
        # Die Beziehung (v1.0) trägt das Erstellungsdatum in creationDateTime.
        $createdUtc = ConvertTo-UtcDateTime -Value (Get-SafeProperty -InputObject $entry.Relationship -Name 'creationDateTime')
        $found.Add([pscustomobject]@{
                Id           = $id
                PolicyId     = $policy.PolicyId
                Version      = $policy.Version
                Kind         = $entry.Kind
                TemplateName = $entry.TemplateName
                CreatedUtc   = $createdUtc
                RoleNames    = @(Get-SnapshotRoleName -Snapshot $snapshot)
                Applications = @(Get-SnapshotApplicationText -Snapshot $snapshot)
                Relationship = $entry.Relationship
                Decision     = 'Offered'
            })
    }

    return $found.ToArray()
}

function Get-TerminationTemplateText {
    <#
    .SYNOPSIS
        Nennt das Template eines Kandidaten für das Log: den Namen oder "(keines)" bei einer verwaisten Beziehung.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Candidate
    )

    if ($Candidate.TemplateName) {
        return "'$($Candidate.TemplateName)'"
    }

    return '(keines)'
}

function Get-TerminationLabel {
    <#
    .SYNOPSIS
        Bildet die Bezeichnung eines Kandidaten für das Log: Beziehungs-ID, policyId und Template.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Candidate
    )

    return "Beziehung $($Candidate.Id) (policyId '$($Candidate.PolicyId)', Template $(Get-TerminationTemplateText -Candidate $Candidate))"
}

function Get-TerminationReasonText {
    <#
    .SYNOPSIS
        Nennt den Grund für das Angebot zum Beenden: fehlendes Template mit Template-ID oder leeres Template mit Namen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Candidate
    )

    if ($Candidate.Kind -eq 'Empty') {
        return "leeres Template $($Candidate.TemplateName)"
    }

    return "kein zugehöriges Template (fehlende Template-ID: $($Candidate.PolicyId))"
}

function Get-TerminationPromptContext {
    <#
    .SYNOPSIS
        Baut alle Angaben, Zeilen und den Konsolenrahmen für die Rückfrage zu genau einer Beziehung in der Phase BEENDEN.
    .DESCRIPTION
        Rein rechnerisch. Zeigt Beziehungs-ID, Member-FQDN und Tenant-ID, Grund (Orphan: "kein zugehöriges Template" mit
        der fehlenden Template-ID; Empty: "leeres Template <Name>"), policyId, Version, Erstellungsdatum, Rollennamen und
        Anwendungen des Snapshots, die Folge ("Beenden entfernt, was diese Beziehung im Member-Tenant bereitgestellt hat
        (<Rollen>). Das ist nicht umkehrbar."), ob eine weitere aktive Beziehung eine dieser Rollen ebenfalls gewährt
        oder "Diese Rollen entfallen vollständig.", eine Zusatzwarnung bei der letzten aktiven Beziehung außer default und
        einen Hinweis, wenn die Beziehung auf dem Weg über Delegation die Rolle der aktuellen Sitzung trägt (wird zuletzt
        beendet). Die erwartete Eingabe sind die ersten 8 Zeichen der Beziehungs-ID.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Candidate,

        [Parameter(Mandatory)]
        [int] $Position,

        [Parameter(Mandatory)]
        [int] $Total,

        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [object[]] $ActiveRelationships = @(),

        [string[]] $ExcludedIds = @(),

        [object[]] $RoleInUse = @(),

        [int] $PlannedNewCount = 0
    )

    $id = [string] $Candidate.Id
    $prefixLength = [Math]::Min(8, $id.Length)
    $expectedInput = $id.Substring(0, $prefixLength)
    $reasonText = Get-TerminationReasonText -Candidate $Candidate
    $versionText = Get-VersionText -Value $Candidate.Version
    $createdUtcValue = Get-SafeProperty -InputObject $Candidate -Name 'CreatedUtc'
    # Nur ein wirklich fehlendes Feld creationDateTime gilt als nicht verfügbar.
    $createdBoxText = if ($null -eq $createdUtcValue) {
        'erstellt: nicht verfügbar'
    }
    else {
        "erstellt $(Format-UtcAndLocalTime -Utc $createdUtcValue)"
    }
    $createdDetailText = if ($null -eq $createdUtcValue) {
        'erstellt: nicht verfügbar'
    }
    else {
        "erstellt am $(Format-UtcAndLocalTime -Utc $createdUtcValue)"
    }
    $roles = @(Get-SafeArray -InputObject $Candidate -Name 'RoleNames')
    $roleText = if ($roles.Count -gt 0) { $roles -join ', ' } else { 'keine' }
    $applications = @(Get-SafeArray -InputObject $Candidate -Name 'Applications')
    $applicationText = if ($applications.Count -gt 0) { $applications -join ', ' } else { 'keine' }
    $consequenceLine = "Beenden entfernt, was diese Beziehung im Member-Tenant bereitgestellt hat ($roleText). Das ist nicht umkehrbar."

    $excludedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    [void] $excludedSet.Add($id)

    foreach ($excludedId in @($ExcludedIds)) {
        if ($excludedId) {
            [void] $excludedSet.Add([string] $excludedId)
        }
    }

    $remainingActive = @(
        $ActiveRelationships | Where-Object {
            $null -ne $_ -and
            [string] (Get-SafeProperty -InputObject $_ -Name 'status') -eq 'active' -and
            -not $excludedSet.Contains([string] (Get-SafeProperty -InputObject $_ -Name 'id'))
        }
    )

    $coverage = Get-SnapshotRoleCoverage -Relationship $Candidate.Relationship -RemainingActive $remainingActive -FallbackRoleName $roles
    $sharedRoles = $coverage.Kept
    $droppedRoles = $coverage.Dropped

    $sharedRoleLine = if ($sharedRoles.Count -gt 0 -and $droppedRoles.Count -gt 0) {
        "Eine weitere aktive Beziehung gewährt ebenfalls: $($sharedRoles -join ', '); vollständig entfallen: $($droppedRoles -join ', ')."
    }
    elseif ($sharedRoles.Count -gt 0) {
        "Eine weitere aktive Beziehung gewährt ebenfalls: $($sharedRoles -join ', ')."
    }
    else {
        'Diese Rollen entfallen vollständig.'
    }

    $remainingNonDefault = @(
        $remainingActive | Where-Object {
            (Get-RelationshipPolicy -Relationship $_).PolicyId -ne $script:DefaultTemplateId
        }
    ).Count + $PlannedNewCount
    $isLastRelationship = ($remainingNonDefault -le 0)
    $lastRelationshipLine = if ($isLastRelationship) {
        "Warnung: Dies ist die letzte aktive Beziehung außer '$($script:DefaultTemplateId)'; danach besteht im Member keine aktive Beziehung mehr außer '$($script:DefaultTemplateId)'."
    }
    else {
        ''
    }

    $carrierRoles = [System.Collections.Generic.List[string]]::new()

    foreach ($sessionRole in @($RoleInUse)) {
        if (Test-RelationshipGrantsRole -Relationship $Candidate.Relationship -RoleDisplayName ([string] $sessionRole.Name) -RoleDefinitionId ([string] $sessionRole.Id)) {
            $sessionRoleName = [string] $sessionRole.Name

            if (-not $carrierRoles.Contains($sessionRoleName)) {
                $carrierRoles.Add($sessionRoleName)
            }
        }
    }

    $isCarrier = ($carrierRoles.Count -gt 0)
    $carrierLine = if ($isCarrier) {
        "Hinweis: Diese Beziehung trägt die Rolle der aktuellen Sitzung ($($carrierRoles -join ', '), Delegation) und wird zuletzt beendet."
    }
    else {
        ''
    }

    $detail = [System.Collections.Generic.List[string]]::new()
    $detail.Add("Beenden $Position von ${Total}: Beziehung (ID: $id) mit dem Tenant $MemberFqdn (Tenant-ID: $MemberTenantId) — Grund: $reasonText.")
    $detail.Add("Snapshot der Beziehung: policyId '$($Candidate.PolicyId)', Version $versionText, $createdDetailText, Rollen: $roleText, Anwendungen: $applicationText.")
    $detail.Add($consequenceLine)
    $detail.Add($sharedRoleLine)

    if ($lastRelationshipLine) {
        $detail.Add($lastRelationshipLine)
    }

    if ($carrierLine) {
        $detail.Add($carrierLine)
    }

    $dot = $script:ConsoleDot
    $boxRows = [System.Collections.Generic.List[object]]::new()
    $boxRows.Add([pscustomobject]@{ Label = 'Beziehung'; Text = $id; Color = '' })
    $boxRows.Add([pscustomobject]@{ Label = 'Tenant'; Text = "$MemberFqdn ($MemberTenantId)"; Color = '' })
    $boxRows.Add([pscustomobject]@{ Label = 'Grund'; Text = $reasonText; Color = 'Yellow' })
    $boxRows.Add([pscustomobject]@{ Label = 'Snapshot'; Text = "policyId $($Candidate.PolicyId) $dot Version $versionText $dot $createdBoxText"; Color = '' })
    $boxRows.Add([pscustomobject]@{ Label = 'Rollen'; Text = $roleText; Color = '' })
    $boxRows.Add([pscustomobject]@{ Label = 'Anwendung'; Text = $applicationText; Color = '' })
    $boxRows.Add([pscustomobject]@{ Label = 'Folge'; Text = $consequenceLine; Color = 'Yellow' })
    $boxRows.Add([pscustomobject]@{ Label = 'Abdeckung'; Text = $sharedRoleLine; Color = if ($sharedRoles.Count -eq 0) { 'Yellow' } else { '' } })

    # Im Rahmen steht das Wort schon als Bezeichnung; der Text der Zeile verliert daher sein Präfix.
    if ($lastRelationshipLine) {
        $boxRows.Add([pscustomobject]@{ Label = 'Warnung'; Text = ($lastRelationshipLine -replace '^Warnung:\s*', ''); Color = 'Red' })
    }

    if ($carrierLine) {
        $boxRows.Add([pscustomobject]@{ Label = 'Hinweis'; Text = ($carrierLine -replace '^Hinweis:\s*', ''); Color = 'Cyan' })
    }

    $prompt = (
        "Beenden $Position von ${Total}: Zum Beenden der Beziehung $id die ersten $prefixLength Zeichen der " +
        "Beziehungs-ID eingeben ('$expectedInput'); jede andere Eingabe oder Leerzeile bedeutet Nein (Vorgabe: Nein):"
    )

    return [pscustomobject]@{
        ExpectedInput      = $expectedInput
        Prompt             = $prompt
        Detail             = $detail.ToArray()
        BoxRows            = $boxRows.ToArray()
        IsLastRelationship = $isLastRelationship
        IsCarrier          = $isCarrier
        SharedRoles        = $sharedRoles.ToArray()
    }
}

function Resolve-TerminationPrerequisite {
    <#
    .SYNOPSIS
        Prüft in der Phase BEENDEN vor jeder Frage die Voraussetzungen: Scope im Token und Rolle zum Beenden.
    .DESCRIPTION
        Der Aufruf gehört in die Member-Sitzung. Geprüft werden:
          1. Der optionale Scope TenantGovernance-Relationship.ReadWrite.All im gehaltenen Token.
          2. Die Rolle zum Beenden:
             - Delegiertes Konto (RoleDelegated): im Claim wids 'Tenant Governance Relationship Administrator',
               ersatzweise 'Global Administrator' (Initialize-DelegatedTerminationRole; kein PIM-Aufruf, keine
               Aktivierung, keine zweite Anmeldung).
             - Member-Konto mit Benutzerobjekt: bestehende PIM-Reihenfolge ('Tenant Governance Relationship
               Administrator' aktiv, dann berechtigt; sonst 'Global Administrator' aktiv, dann berechtigt;
               Resolve-TerminationRolePlan). Die Funktion liest dafür nur PIM und aktiviert, erneuert und meldet nichts
               an: Muss die Rolle aktiviert oder erneuert werden oder fehlt sie im Token (zweite Anmeldung), liefert sie
               den Schritt in Pending. Complete-TerminationRole führt ihn erst nach der ersten richtig getippten
               Bestätigung aus. Fehlt der Scope schon im Token, entsteht kein solcher Schritt. Eine bald ablaufende
               aktive Rolle (weniger als 15 Minuten) wird nur mit -RenewExpiringRole und nur als PIM-Aktivierung
               (Assert-RoleRenewable) erneuert; sonst fehlt sie.
        Fehlt etwas, gibt die Funktion selbst keine Warnung für das Fehlende aus, sondern liefert die Liste des Fehlenden
        zurück, damit der Aufrufer genau eine gesammelte Meldung ausgibt und keine Frage stellt.
    .OUTPUTS
        PSCustomObject mit Ready (bool), Missing (string[]) und Pending ($null oder der aufgeschobene Schritt mit Action
        Activate, Renew oder SignIn, Plan, PrincipalId und Lifetime).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [switch] $RenewExpiringRole
    )

    Assert-ActiveSession -Session $Session
    Assert-SessionKind -Kind Member -Operation 'Resolve-TerminationPrerequisite'

    $fqdn = [string] $Session.TenantFqdn
    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $missing = [System.Collections.Generic.List[string]]::new()
    $scopes = @(Get-SafeArray -InputObject $Session.Claims -Name 'Scopes')
    $hasScope = ($scopes -contains $script:TerminationScope)

    if (-not $hasScope) {
        $missing.Add(
            "Berechtigung $($script:TerminationScope) im Token (Voraussetzung; die Administratoreinwilligung wird " +
            'vorab durch Atruvia bereitgestellt)'
        )
    }

    if ([bool] (Get-SafeProperty -InputObject $Session -Name 'TerminationRoleReady' -Default $false)) {
        if (-not $hasScope) {
            return [pscustomobject]@{ Ready = $false; Missing = $missing.ToArray(); Pending = $null }
        }

        return [pscustomobject]@{ Ready = $true; Missing = @(); Pending = $null }
    }

    if ([bool] (Get-SafeProperty -InputObject $Session -Name 'RoleDelegated' -Default $false)) {
        $delegated = Initialize-DelegatedTerminationRole -Session $Session -ScopePresent $hasScope

        if ($delegated.MissingRole) {
            $missing.Add([string] $delegated.MissingRole)
        }

        return [pscustomobject]@{ Ready = [bool] ($hasScope -and $delegated.Ready); Missing = $missing.ToArray(); Pending = $null }
    }

    try {
        $principal = Get-SignedInPrincipalId
        $activeRoles = @(Get-GovernanceRoleInstance -Kind Active -IncludeTerminationRole)
        $eligibleRoles = @()
        $terminationActive = @(
            $activeRoles | Where-Object { [string]::Equals([string] $_.RoleName, $script:TerminationRoleName, $comparison) }
        )

        if ($terminationActive.Count -eq 0) {
            $eligibleRoles = @(Get-GovernanceRoleInstance -Kind Eligible -IncludeTerminationRole)
        }
    }
    catch {
        $failure = Get-PimFailureMessage -ErrorRecord $_
        $problem = "PIM-Prüfung der Rolle zum Beenden fehlgeschlagen ($failure)"
        $Session.TerminationRoleProblem = $problem
        $missing.Add($problem)

        return [pscustomobject]@{ Ready = $false; Missing = $missing.ToArray(); Pending = $null }
    }

    $primaryRole = [pscustomobject]@{
        RoleName         = [string] $Session.RoleName
        RoleDefinitionId = [string] $Session.RoleDefinitionId
    }
    $plan = Resolve-TerminationRolePlan -ActiveRoles $activeRoles -EligibleRoles $eligibleRoles -PrimaryRole $primaryRole

    if ($plan.Decision -eq 'None') {
        $problem = (
            "aktive oder in PIM aktivierbare Rolle '$($script:TerminationRoleName)' (ersatzweise " +
            "'$($script:FallbackGovernanceRoleName)'; '$($script:PrimaryGovernanceRoleName)' genügt nicht)"
        )
        $Session.TerminationRoleProblem = $problem
        $missing.Add($problem)

        return [pscustomobject]@{ Ready = $false; Missing = $missing.ToArray(); Pending = $null }
    }

    # Fehlt bereits der Scope im Token, wird keine Rolle in PIM aktiviert und keine zweite Anmeldung geöffnet.
    if (-not $hasScope) {
        $Session.TerminationRoleProblem = ($missing -join '; ')

        return [pscustomobject]@{ Ready = $false; Missing = $missing.ToArray(); Pending = $null }
    }

    $heldWids = @(Get-SafeArray -InputObject $Session.Claims -Name 'Wids')

    if ($plan.Same) {
        Write-Log -Detail -Message "Die Rolle '$($plan.RoleName)' dient in '$fqdn' auch zum Beenden von Beziehungen."

        if ($plan.IsFallback) {
            Write-TerminationFallbackWarning -Session $Session -Plan $plan
        }

        $sameActivated = [bool] (Get-SafeProperty -InputObject $Session -Name 'RoleActivated' -Default $false)
        Set-TerminationRoleState -Session $Session -Plan $plan -Entries @($plan.ActiveEntries) -Activated $sameActivated

        return [pscustomobject]@{ Ready = $true; Missing = @(); Pending = $null }
    }

    $action = 'Activate'
    $terminationLifetime = $null

    if ($plan.Decision -eq 'UseActive') {
        $terminationLifetime = Get-RoleLifetime -Entries @($plan.ActiveEntries)
        $terminationRemaining = if ($null -eq $terminationLifetime.Minutes) { 'unbefristet' } else { "$($terminationLifetime.Minutes) Minuten" }

        if ($terminationLifetime.TooShort) {
            # Dieselben Regeln wie bei der Rolle des Members: nur eine PIM-Aktivierung, nur mit -RenewExpiringRole.
            try {
                Assert-RoleRenewable -Entries @($plan.ActiveEntries) -Lifetime $terminationLifetime -TenantFqdn $fqdn
            }
            catch {
                $renewText = (([string] $_.Exception.Message).Trim() -replace '\s*Es wurde nichts deaktiviert; der Tenant wird nicht weiterverarbeitet\.$', '')
                $problem = "erneuerbare Rolle zum Beenden '$($plan.RoleName)': $renewText"
                $Session.TerminationRoleProblem = $problem
                $missing.Add($problem)

                return [pscustomobject]@{ Ready = $false; Missing = $missing.ToArray(); Pending = $null }
            }

            if (-not $RenewExpiringRole) {
                $problem = (
                    "aktive Rolle '$($plan.RoleName)' mit mindestens $($script:MinimumRemainingMinutes) Minuten " +
                    "Restlaufzeit (aktuell $($terminationLifetime.Minutes) Minuten). Das Skript deaktiviert eine aktive " +
                    'Rolle nur mit -RenewExpiringRole; bitte die Rolle im Entra Admin Center deaktivieren und das Skript ' +
                    'erneut starten oder es mit -RenewExpiringRole starten'
                )
                $Session.TerminationRoleProblem = $problem
                $missing.Add($problem)

                return [pscustomobject]@{ Ready = $false; Missing = $missing.ToArray(); Pending = $null }
            }

            $action = 'Renew'
        }
        elseif ($heldWids -contains [string] $plan.RoleDefinitionId) {
            Write-Log -Detail -Message (
                "Rolle zum Beenden '$($plan.RoleName)' ist in '$fqdn' bereits aktiv, Restlaufzeit $terminationRemaining; " +
                'das Token enthält sie (Claim wids).'
            )

            if ($plan.IsFallback) {
                Write-TerminationFallbackWarning -Session $Session -Plan $plan
            }

            Set-TerminationRoleState -Session $Session -Plan $plan -Entries @($plan.ActiveEntries) -Activated $false

            return [pscustomobject]@{ Ready = $true; Missing = @(); Pending = $null }
        }
        else {
            $action = 'SignIn'
        }
    }

    # Nichts wird jetzt aktiviert, erneuert oder angemeldet: erst nach der ersten richtig getippten Bestätigung.
    $stepText = switch ($action) {
        'Renew' { "ist aktiv, hat aber nur noch $($terminationLifetime.Minutes) Minuten Restlaufzeit und wird erneuert (deaktivieren, danach aktivieren) und mit einer zweiten Anmeldung ins Token übernommen" }
        'SignIn' { "ist aktiv (Restlaufzeit $terminationRemaining), fehlt aber im Token und wird mit einer zweiten Anmeldung übernommen" }
        default { 'ist in PIM berechtigt und wird aktiviert und mit einer zweiten Anmeldung ins Token übernommen' }
    }
    Write-Log -Symbol Info -Indent 2 -Message (
        "${fqdn}: Rolle zum Beenden '$($plan.RoleName)' $stepText, erst nach der ersten richtig getippten " +
        'Bestätigung. Vorher wird nichts aktiviert.'
    )

    $pending = [pscustomobject]@{
        Action      = $action
        Plan        = $plan
        PrincipalId = [string] $principal.Id
        Lifetime    = $terminationLifetime
    }

    return [pscustomobject]@{ Ready = $true; Missing = @(); Pending = $pending }
}

function Set-TerminationRoleState {
    <#
    .SYNOPSIS
        Hält die Rolle zum Beenden auf der Member-Sitzung fest (Weg über PIM): Name, ID, Aktivierung und Ende.
    .PARAMETER Plan
        Das Ergebnis von Resolve-TerminationRolePlan.
    .PARAMETER Entries
        Die aktiven Einträge der Rolle; das späteste Ende begrenzt die Restlaufzeit (bei Same das Ende der Member-Rolle).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Plan,

        [object[]] $Entries = @(),

        [bool] $Activated = $false
    )

    $Session.TerminationRoleName = [string] $Plan.RoleName
    $Session.TerminationRoleDefinitionId = [string] $Plan.RoleDefinitionId
    $Session.TerminationRoleActivated = $Activated
    $Session.TerminationRoleDelegated = $false
    $Session.TerminationRoleEndUtc = if ($Plan.Same) { $Session.RoleEndUtc } else { Get-RoleEndUtc -Entries @($Entries) }
    $Session.TerminationRoleProblem = ''
    $Session.TerminationRoleReady = $true
}

function Write-TerminationFallbackWarning {
    <#
    .SYNOPSIS
        Gibt die Rückfall-Warnung für 'Global Administrator' als Rolle zum Beenden aus (Weg über PIM), höchstens einmal je Rolle und Tenant.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Plan
    )

    Write-RoleFallbackWarning -Session $Session -RoleDisplayName ([string] $Plan.RoleName) -Message (
        "Rückfall auf '$($Plan.RoleName)' zum Beenden in '$($Session.TenantFqdn)': '$($script:TerminationRoleName)' ist " +
        'weder aktiv noch in PIM berechtigt; die Rolle ist weitreichender als zum Beenden einer Beziehung nötig.'
    )
}

function Complete-TerminationRole {
    <#
    .SYNOPSIS
        Führt den aufgeschobenen Schritt für die Rolle zum Beenden aus (Weg über PIM), erst nach der ersten Bestätigung.
    .DESCRIPTION
        Invoke-TerminationPhase ruft die Funktion genau einmal auf: nachdem der Operator die erste Beziehung mit den
        richtigen 8 Zeichen bestätigt hat und bevor etwas beendet wird. Vorher aktiviert das Skript nichts. Je nach
        Pending.Action (Resolve-TerminationPrerequisite):
          - Activate: selfActivate mit Begründung und Ticketangaben, ohne eigene Dauer oder mit
            -RoleActivationDurationMinutes (Resolve-ActivationDuration, Enable-GovernancePimRole), dann warten, bis die
            Rolle aktiv ist.
          - Renew: Erneuerung wie bei der Rolle des Members (Invoke-GovernanceRoleRenewal: selfDeactivate, warten,
            selfActivate). Scheitert die Neuaktivierung nach dem Deaktivieren, ist Fatal gesetzt ('Rolle deaktiviert,
            Neuaktivierung fehlgeschlagen'); der Member wird dann Failed.
          - SignIn: die Rolle ist aktiv und fehlt nur im Token.
        Danach genau eine zweite Anmeldung (Update-GovernanceSessionToken) mit der Rolle des Members und der Rolle zum
        Beenden: Ein neues Token trägt beide Rollen. Fehlt danach die Rolle oder der Scope im Token, liefert die Funktion
        das Fehlende; der Member bleibt Ready, und die Beziehungen zählen als TerminationSkipped.
    .OUTPUTS
        PSCustomObject mit Ready (bool), Missing (Text oder leer) und Fatal (bool).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Pending,

        [ValidateRange(1, 1440)]
        [int] $DurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $Justification = $script:DefaultActivationJustification,

        [string] $TicketNumber = '',

        [string] $TicketSystem = '',

        [int] $ActivationTimeoutSeconds = 60
    )

    Assert-ActiveSession -Session $Session
    Assert-SessionKind -Kind Member -Operation 'Complete-TerminationRole'

    $fqdn = [string] $Session.TenantFqdn
    $plan = $Pending.Plan
    $action = [string] $Pending.Action
    $roleText = [string] $plan.RoleName
    $entries = @($plan.ActiveEntries)
    $activated = $false
    $problem = ''
    $fatal = $false

    if ($action -ne 'SignIn') {
        $operatorMinutes = if ($PSBoundParameters.ContainsKey('DurationMinutes')) { $DurationMinutes } else { $null }

        try {
            $duration = Resolve-ActivationDuration -RoleEntry $plan.Entry -TenantFqdn $fqdn -OperatorMinutes $operatorMinutes
            $durationText = if ($null -ne $duration.Minutes) { "für $($duration.Minutes) Minuten" } else { 'ohne eigene Dauer (der Tenant legt sie fest)' }

            if ($action -eq 'Renew') {
                $renewalParameters = @{
                    PrincipalId    = [string] $Pending.PrincipalId
                    RoleEntry      = $plan.Entry
                    TenantFqdn     = $fqdn
                    Justification  = $Justification
                    TicketNumber   = $TicketNumber
                    TicketSystem   = $TicketSystem
                    TimeoutSeconds = $ActivationTimeoutSeconds
                }

                if ($null -ne $duration.Minutes) {
                    $renewalParameters.DurationMinutes = $duration.Minutes
                }

                $entries = @(Invoke-GovernanceRoleRenewal @renewalParameters)
                $activated = $true
                $Session.TerminationRoleActivated = $true
                $grantedMinutes = Get-RoleActivatedMinutes -Entries $entries
                $grantedText = if ($null -ne $grantedMinutes) { "für $grantedMinutes Minuten" } else { 'ohne Ende' }
                Write-Log -Symbol Done -Indent 2 -Message (
                    "Rolle erneuert: Restlaufzeit vorher $($Pending.Lifetime.Minutes) Minuten, aktiviert $grantedText " +
                    "(Rolle zum Beenden '$roleText' in $fqdn)"
                )
            }
            else {
                Write-Log -Symbol Action -Indent 2 -Message (
                    "Die Rolle zum Beenden '$roleText' ist in $fqdn noch nicht aktiv. Aktiviere sie über PIM $durationText..."
                )
                $enableParameters = @{
                    PrincipalId   = [string] $Pending.PrincipalId
                    RoleEntry     = $plan.Entry
                    Justification = $Justification
                    TicketNumber  = $TicketNumber
                    TicketSystem  = $TicketSystem
                }

                if ($null -ne $duration.Minutes) {
                    $enableParameters.DurationMinutes = $duration.Minutes
                }

                $activation = Enable-GovernancePimRole @enableParameters
                $entries = @(Wait-GovernanceRoleActivation -RoleEntry $plan.Entry -TimeoutSeconds $ActivationTimeoutSeconds)
                $activated = -not $activation.AlreadyActive
                # Sofort festhalten: Scheitert ein späterer Schritt, ist die Rolle in PIM trotzdem aktiviert.
                $Session.TerminationRoleActivated = $activated
                $untilUtc = Get-RoleEndUtc -Entries $entries
                $untilText = if ($null -ne $untilUtc) { ", gültig bis $(Format-UtcAndLocalTime -Utc $untilUtc)" } else { '' }
                Write-Log -Symbol Done -Indent 2 -Message "PIM-Rolle zum Beenden '$roleText' in $fqdn aktiviert (Status: $($activation.Status)$untilText)."
            }
        }
        catch {
            $failureText = ([string] $_.Exception.Message).Trim()
            $fatal = $failureText.StartsWith('Rolle deaktiviert, Neuaktivierung fehlgeschlagen', [System.StringComparison]::Ordinal)
            $problem = if ($fatal) {
                $failureText
            }
            else {
                "Rolle '$roleText' konnte über PIM nicht aktiviert werden ($failureText)"
            }
        }

        if (-not $problem) {
            $activatedLifetime = Get-RoleLifetime -Entries $entries

            if ($activatedLifetime.TooShort) {
                $problem = (
                    "aktivierte Rolle '$roleText' gilt nur noch $($activatedLifetime.Minutes) Minuten " +
                    "(erforderlich sind mindestens $($script:MinimumRemainingMinutes) Minuten)"
                )
            }
        }
    }

    if (-not $problem) {
        if ($plan.IsFallback) {
            Write-TerminationFallbackWarning -Session $Session -Plan $plan
        }

        # Genau eine zweite Anmeldung: Das neue Token trägt die Rolle des Members und die Rolle zum Beenden.
        $updateParameters = @{
            Session             = $Session
            RoleEntry           = [pscustomobject]@{
                RoleName         = [string] $Session.RoleName
                RoleDefinitionId = [string] $Session.RoleDefinitionId
            }
            AdditionalRoleEntry = @($plan.Entry)
        }

        if ($action -eq 'Renew') {
            $updateParameters.AfterRenewal = $true
            $updateParameters.RenewedRoleName = $roleText
        }

        try {
            $tokenUpdate = Update-GovernanceSessionToken @updateParameters

            if (@($tokenUpdate.MissingAdditional).Count -gt 0) {
                $problem = "Rolle '$roleText' fehlt auch nach der zweiten Anmeldung im Claim wids des Tokens"
            }
            elseif (@(Get-SafeArray -InputObject $Session.Claims -Name 'Scopes') -notcontains $script:TerminationScope) {
                $problem = "Berechtigung $($script:TerminationScope) fehlt im neuen Token"
            }
        }
        catch {
            $problem = (
                "zweite Anmeldung für die Rolle zum Beenden '$roleText' fehlgeschlagen; das gehaltene Token " +
                "bleibt in Gebrauch ($(Protect-SensitiveText -Value ([string] $_.Exception.Message).Trim()))"
            )
        }
    }

    if ($problem) {
        $Session.TerminationRoleProblem = $problem

        return [pscustomobject]@{ Ready = $false; Missing = $problem; Fatal = $fatal }
    }

    Set-TerminationRoleState -Session $Session -Plan $plan -Entries $entries -Activated $activated

    return [pscustomobject]@{ Ready = $true; Missing = ''; Fatal = $false }
}

function Get-DelegatedRoleInUse {
    <#
    .SYNOPSIS
        Nennt die Rollen der Sitzung, die über Delegation aus einer Beziehung stammen (Name und ID, ohne Doppelte).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $roles = [System.Collections.Generic.List[object]]::new()
    $pairs = @(
        , @('RoleDelegated', 'RoleName', 'RoleDefinitionId')
        , @('TerminationRoleDelegated', 'TerminationRoleName', 'TerminationRoleDefinitionId')
    )

    foreach ($pair in $pairs) {
        $name = [string] (Get-SafeProperty -InputObject $Session -Name $pair[1])
        $id = [string] (Get-SafeProperty -InputObject $Session -Name $pair[2])

        if (-not [bool] (Get-SafeProperty -InputObject $Session -Name $pair[0] -Default $false) -or -not $name) {
            continue
        }

        if (@($roles | Where-Object { [string]::Equals([string] $_.Id, $id, [System.StringComparison]::OrdinalIgnoreCase) }).Count -eq 0) {
            $roles.Add([pscustomobject]@{ Name = $name; Id = $id })
        }
    }

    return $roles.ToArray()
}

function Get-TerminationLockout {
    <#
    .SYNOPSIS
        Nennt die Rollen, die nach dem Beenden keine der verbleibenden aktiven Beziehungen mehr gewährt (Selbstaussperrung).
    .DESCRIPTION
        Rein rechnerisch, über die Snapshots (Test-RelationshipGrantsRole). Aufruf immer mit @(...).
    .PARAMETER Remaining
        Die aktiven Beziehungen, die nach dem Beenden übrig bleiben (auch die in diesem Lauf erneuerten).
    .PARAMETER RoleInUse
        Die Rollen, die die Sitzung über Delegation trägt (Get-DelegatedRoleInUse).
    #>
    param(
        [object[]] $Remaining = @(),

        [object[]] $RoleInUse = @()
    )

    foreach ($role in @($RoleInUse)) {
        $granted = $false

        foreach ($relationship in @($Remaining)) {
            if (Test-RelationshipGrantsRole -Relationship $relationship -RoleDisplayName ([string] $role.Name) -RoleDefinitionId ([string] $role.Id)) {
                $granted = $true
                break
            }
        }

        if (-not $granted) {
            [string] $role.Name
        }
    }
}

function Stop-GovernanceRelationship {
    <#
    .SYNOPSIS
        Beendet im Member eine Governance-Beziehung (PATCH status = terminated, v1.0).
    .DESCRIPTION
        PATCH /directory/tenantGovernance/governanceRelationships/{id} (v1.0) mit { "status": "terminated" } über
        Invoke-Graph, in der Member-Sitzung. Es gibt keinen Rückfall auf beta; lehnt Graph ab, geht der Fehler an den
        Aufrufer (Invoke-RelationshipTermination protokolliert Status, error.code und error.message). Die Funktion hat
        bewusst kein ShouldProcess: Die getippte Rückfrage in Invoke-TerminationPhase ersetzt es; -Confirm:$false
        bedeutet dort "nicht beenden". Unter -WhatIf lässt Invoke-Graph nichts durch. Die Antwort zeigt den Zustand
        nicht verlässlich; ob die Beziehung nicht mehr aktiv ist, prüft Confirm-RelationshipTerminated im Master.
    .PARAMETER RelationshipId
        ID der Beziehung.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RelationshipId
    )

    Assert-SessionKind -Kind Member -Operation 'Stop-GovernanceRelationship'

    if ($RelationshipId -notmatch $script:SafeIdPattern) {
        throw "Ungültige Beziehungs-ID: $RelationshipId"
    }

    $uri = '{0}/{1}' -f $script:RelationshipsEndpoint, $RelationshipId
    $body = [ordered]@{ status = 'terminated' }
    $null = Invoke-Graph -Method PATCH -Uri $uri -Body $body
}

function Confirm-RelationshipTerminated {
    <#
    .SYNOPSIS
        Prüft im Master mit Backoff, dass eine Beziehung nicht mehr aktiv ist.
    .DESCRIPTION
        Der Aufruf gehört in die Master-Sitzung. Die Funktion liest die Beziehungen des Members (Backoff 2, 4, 8, 16,
        danach 30 Sekunden) bis -TimeoutSeconds, bis die Beziehung nicht mehr den Status active hat oder nicht mehr
        erscheint. Ein Graph-Fehler beim Lesen geht an den Aufrufer.
    .OUTPUTS
        PSCustomObject mit Terminated, Status (zuletzt gelesen; leer, wenn die Beziehung nicht mehr erscheint) und Found.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $RelationshipId,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-SessionKind -Kind Master -Operation 'Confirm-RelationshipTerminated'

    $seen = @{ Status = ''; Found = $false }
    $waitParameters = @{
        Description    = 'Die Beziehung ist im Master noch aktiv (Propagation)'
        TimeoutSeconds = $TimeoutSeconds
        Condition      = {
            $relationships = @(Get-GovernanceRelationship -GovernedTenantId $MemberTenantId -GoverningTenantId $MasterTenantId)
            $entry = $relationships |
                Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'id') -eq $RelationshipId } |
                Select-Object -First 1
            $seen.Found = ($null -ne $entry)
            $seen.Status = if ($null -ne $entry) { [string] (Get-SafeProperty -InputObject $entry -Name 'status') } else { '' }

            return ($null -eq $entry) -or ($seen.Status -ne 'active')
        }
    }
    $outcome = Wait-GovernanceCondition @waitParameters

    return [pscustomobject]@{
        Terminated = [bool] $outcome.Met
        Status     = [string] $seen.Status
        Found      = [bool] $seen.Found
    }
}

function Select-CurrentTermination {
    <#
    .SYNOPSIS
        Prüft eine bestätigte Beziehung vor dem PATCH noch einmal an den Templates und Beziehungen, die der Master jetzt zeigt.
    .DESCRIPTION
        Die Phase BEENDEN liest vor den Fragen nur die Beziehungen erneut; die Templates stammen aus der Ermittlung zu
        Beginn des Members. Zwischen der Ermittlung, der Frage und dem PATCH kann der Master ein Template ändern (etwa
        erhält ein leeres Template Rollen, oder das Template einer verwaisten Beziehung ist wieder da). Ein Ja darf dann
        nicht mehr gelten, denn das Beenden ist nicht umkehrbar. Die Funktion liest deshalb nach dem Ja die Templates der
        Tenant-Gruppe und die Beziehungen des Members erneut (nur lesend, in der Master-Sitzung) und wendet dieselbe Auswahl
        an wie die Phase BEENDEN (Get-ReconciliationPlan, Get-TerminationCandidate).
        Ein Eintrag geht weiter, wenn die Beziehung noch derselbe Fall ist (gleiche Art Orphan oder Empty, gleiche
        policyId) oder im Master nicht mehr aktiv ist (Invoke-RelationshipTermination zählt sie dann als Gone). Jeder
        andere Eintrag wird nicht beendet und zählt als übersprungen (TerminationSkipped, kein Fehlschlag des Members, weil
        nichts gesendet wurde). Lässt sich nicht erneut lesen, ist das Präfix unbekannt oder liefert der Master kein
        einziges Template, wird nichts beendet: Eine leere Liste darf nie jede Beziehung zum Orphan machen.
        Jede Entscheidung wird mit Beziehungs-ID, policyId, Templatename, Antwort und Ergebnis protokolliert.
    .PARAMETER Confirmed
        Einträge mit Candidate (oder Kandidaten direkt) und Answer (protokollierte Antwort), wie Invoke-RelationshipTermination
        sie erwartet. Die Einträge werden unverändert weitergegeben.
    .PARAMETER Prefix
        Template-Präfix der Tenant-Gruppe des Members.
    .OUTPUTS
        PSCustomObject mit Proceed (die weitergehenden Einträge), Skipped (je Eintrag Candidate und Reason) und
        Relationship (die frisch gelesenen Beziehungen des Members; leer, wenn nicht gelesen werden konnte).
    #>
    param(
        [Parameter(Mandatory)]
        [object[]] $Confirmed,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [string] $Prefix = '',

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MemberFqdn
    )

    $proceed = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()

    # Je Eintrag der Kandidat und die protokollierte Antwort (wie in Invoke-RelationshipTermination).
    $entries = [System.Collections.Generic.List[object]]::new()

    foreach ($item in @($Confirmed)) {
        $nestedCandidate = Get-SafeProperty -InputObject $item -Name 'Candidate'
        $candidate = if ($null -ne $nestedCandidate) { $nestedCandidate } else { $item }
        $candidateId = [string] $candidate.Id
        $answerText = if ($null -ne $nestedCandidate) { [string] (Get-SafeProperty -InputObject $item -Name 'Answer' -Default '') } else { '' }

        if (-not $answerText) {
            $answerText = "'$($candidateId.Substring(0, [Math]::Min(8, $candidateId.Length)))'"
        }

        $entries.Add([pscustomobject]@{ Item = $item; Candidate = $candidate; Answer = $answerText })
    }

    $skipEntry = {
        param(
            [Parameter(Mandatory)]
            [object] $Entry,

            [Parameter(Mandatory)]
            [string] $Reason
        )

        $skipped.Add([pscustomobject]@{ Candidate = $Entry.Candidate; Reason = $Reason })
        Write-Log -Level WARN -Indent 2 -Message (
            "${MemberFqdn}: $(Get-TerminationLabel -Candidate $Entry.Candidate): Antwort $($Entry.Answer), " +
            "Ergebnis: übersprungen ($Reason)."
        )
    }

    $read = $null
    $failure = ''

    if (-not $Prefix) {
        $failure = 'das Template-Präfix der Tenant-Gruppe ist nicht bekannt'
    }
    else {
        try {
            $read = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                $known = [System.Collections.Generic.List[object]]::new()
                $managedTemplates = @(Get-ManagedTemplate -Prefix $Prefix -AllTemplate $known)

                [pscustomobject]@{
                    Template      = $managedTemplates
                    KnownTemplate = $known.ToArray()
                    Relationship  = @(Get-GovernanceRelationship -GovernedTenantId $MemberTenantId -GoverningTenantId $MasterTenantId)
                }
            }
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        }
    }

    if ($null -eq $read) {
        $reason = (
            'Die Templates und Beziehungen konnten nach der Bestätigung im Master nicht erneut gelesen werden ' +
            "($failure); es wird nichts beendet"
        )

        foreach ($entry in $entries) {
            & $skipEntry $entry $reason
        }

        return [pscustomobject]@{ Proceed = @(); Skipped = $skipped.ToArray(); Relationship = @() }
    }

    $freshRelationships = @($read.Relationship)

    if (@($read.KnownTemplate).Count -eq 0) {
        $reason = (
            'Der Master liefert beim erneuten Lesen kein einziges Template; eine leere Liste ist keine Grundlage zum ' +
            'Beenden, die Beziehung wird nicht beendet'
        )

        foreach ($entry in $entries) {
            & $skipEntry $entry $reason
        }

        return [pscustomobject]@{ Proceed = @(); Skipped = $skipped.ToArray(); Relationship = $freshRelationships }
    }

    $reconciliationParameters = @{
        Template      = @($read.Template)
        KnownTemplate = @($read.KnownTemplate)
        Relationship  = $freshRelationships
    }
    $reconciliation = Get-ReconciliationPlan @reconciliationParameters
    $offered = @(Get-TerminationCandidate -Reconciliation $reconciliation -TemplatesLoaded $true)
    $activeIds = @(
        $freshRelationships |
            Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'status') -eq 'active' } |
            ForEach-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'id') }
    )

    foreach ($entry in $entries) {
        $candidate = $entry.Candidate
        $id = [string] $candidate.Id
        $stillTheSame = @(
            $offered | Where-Object {
                [string] $_.Id -eq $id -and [string] $_.Kind -eq [string] $candidate.Kind -and
                [string] $_.PolicyId -eq [string] $candidate.PolicyId
            }
        ).Count -gt 0

        if ($stillTheSame -or $activeIds -notcontains $id) {
            $proceed.Add($entry.Item)
            continue
        }

        $reason = (
            "Nach dem erneuten Lesen der Templates im Master ist die Beziehung kein Fall '$($candidate.Kind)' mehr (ein " +
            'Template oder die Beziehung hat sich seit der Rückfrage geändert); sie wird nicht beendet'
        )
        & $skipEntry $entry $reason
    }

    return [pscustomobject]@{ Proceed = $proceed.ToArray(); Skipped = $skipped.ToArray(); Relationship = $freshRelationships }
}

function Invoke-RelationshipTermination {
    <#
    .SYNOPSIS
        Beendet die durch getippte Eingabe bestätigten Beziehungen im Member einzeln und prüft jede im Master.
    .DESCRIPTION
        Der Aufruf gehört in die Member-Sitzung und läuft in der Phase BEENDEN nach den Rückfragen:
          1. Beziehungen, die eine Rolle der aktuellen Sitzung gewähren (Weg über Delegation), werden ans Ende gestellt,
             damit sie zuletzt beendet werden.
          2. Vor jedem PATCH prüft der Schutz vor Selbstaussperrung (Get-TerminationLockout) an den verbleibenden aktiven
             Beziehungen (einschließlich der in diesem Lauf angelegten und erneuerten), ob jede Rolle der Sitzung weiter
             gewährt wird. Täte das keine mehr, wird diese Beziehung mit einer Warnung übersprungen (Skipped, kein
             Fehlschlag des Members).
          3. PATCH status = terminated (v1.0, Stop-GovernanceRelationship) über Invoke-Graph, einzeln nacheinander, dann im
             Master mit Backoff prüfen, dass die Beziehung nicht mehr aktiv ist (Confirm-RelationshipTerminated). Es gibt
             keinen Rückfall auf beta. Scheitert der PATCH oder die Prüfung im Master, zählt die Beziehung als Failed.
    .PARAMETER Confirmed
        Einträge mit Candidate (oder Kandidaten direkt), Answer (protokollierte Antwort) und optional IsCarrier.
    .PARAMETER FreshRelationship
        Optional. Bereits frisch im Master gelesene Beziehungen des Members; ohne Angabe liest die Funktion sie selbst.
        Die Phase BEENDEN übergibt hier die Beziehungen, die Select-CurrentTermination nach dem Ja gelesen hat.
    .OUTPUTS
        PSCustomObject mit Terminated (Kandidaten), Failed (je Eintrag Candidate und Reason), Skipped (je Eintrag Candidate
        und Reason) und Gone (Kandidaten, die im Master schon nicht mehr aktiv waren).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object[]] $Confirmed,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [AllowNull()]
        [object[]] $FreshRelationship = $null,

        [int] $PositionOffset = 0,

        [int] $TotalCount = 0
    )

    Assert-ActiveSession -Session $MemberSession
    Assert-SessionKind -Kind Member -Operation 'Invoke-RelationshipTermination'

    $terminated = [System.Collections.Generic.List[object]]::new()
    $failed = [System.Collections.Generic.List[object]]::new()
    $skipped = [System.Collections.Generic.List[object]]::new()
    $gone = [System.Collections.Generic.List[object]]::new()
    $terminatedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    $normalized = @(
        foreach ($item in @($Confirmed)) {
            $nestedCandidate = Get-SafeProperty -InputObject $item -Name 'Candidate'

            if ($null -ne $nestedCandidate) {
                $ans = [string] (Get-SafeProperty -InputObject $item -Name 'Answer' -Default '')
                [pscustomobject]@{
                    Candidate = $nestedCandidate
                    Answer    = if ($ans) { $ans } else { "'$(([string] $nestedCandidate.Id).Substring(0, [Math]::Min(8, ([string] $nestedCandidate.Id).Length)))'" }
                }
            }
            else {
                $cid = [string] $item.Id
                [pscustomobject]@{
                    Candidate = $item
                    Answer    = "'$($cid.Substring(0, [Math]::Min(8, $cid.Length)))'"
                }
            }
        }
    )

    if ($null -ne $FreshRelationship) {
        $fresh = @($FreshRelationship)
    }
    else {
        try {
            $fresh = @(
                Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                    @(Get-GovernanceRelationship -GovernedTenantId $MemberTenantId -GoverningTenantId $MasterTenantId)
                }
            )
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
            $reason = "Die Beziehungen konnten vor dem Beenden im Master nicht gelesen werden: $failure"
            Write-Log -Level WARN -Indent 2 -Message "${MemberFqdn}: $reason"

            foreach ($entry in $normalized) {
                $skipped.Add([pscustomobject]@{ Candidate = $entry.Candidate; Reason = $reason })
                Write-Log -Level WARN -Indent 2 -Message (
                    "${MemberFqdn}: $(Get-TerminationLabel -Candidate $entry.Candidate): Antwort $($entry.Answer), " +
                    "Ergebnis: übersprungen ($reason)."
                )
            }

            return [pscustomobject]@{
                Terminated = @()
                Failed     = @()
                Skipped    = $skipped.ToArray()
                Gone       = @()
            }
        }
    }

    $roleInUse = @(Get-DelegatedRoleInUse -Session $MemberSession)
    $freshById = @{}

    foreach ($relationship in $fresh) {
        $freshById[[string] (Get-SafeProperty -InputObject $relationship -Name 'id')] = $relationship
    }

    # Beziehungen, die eine Rolle der Sitzung gewähren, kommen zuletzt (die Reihenfolge sonst bleibt).
    $others = [System.Collections.Generic.List[object]]::new()
    $carriers = [System.Collections.Generic.List[object]]::new()

    foreach ($entry in $normalized) {
        $candidate = $entry.Candidate
        $isCarrier = $false
        $relationshipObj = if ($freshById.ContainsKey([string] $candidate.Id)) { $freshById[[string] $candidate.Id] } else { $candidate.Relationship }

        foreach ($role in $roleInUse) {
            $grantParameters = @{
                Relationship     = $relationshipObj
                RoleDisplayName  = [string] $role.Name
                RoleDefinitionId = [string] $role.Id
            }

            if (Test-RelationshipGrantsRole @grantParameters) {
                $isCarrier = $true
            }
        }

        if ($isCarrier) { $carriers.Add($entry) } else { $others.Add($entry) }
    }

    $ordered = @($others) + @($carriers)
    $totalOrdered = $ordered.Count
    $position = 0
    $abortReason = ''

    # Nach einer Rollenaktivierung dieser Sitzung darf Invoke-Graph einmal HTTP 403 wiederholen (Verzeichnisreplikation).
    if ([bool] (Get-SafeProperty -InputObject $MemberSession -Name 'TerminationRoleActivated' -Default $false)) {
        $MemberSession.ForbiddenRetryRemaining = 1
    }

    try {
        foreach ($entry in $ordered) {
            $position++
            $candidate = $entry.Candidate
            $answerText = [string] $entry.Answer
            $id = [string] $candidate.Id
            $label = Get-TerminationLabel -Candidate $candidate
            $displayPosition = $PositionOffset + $position
            $displayTotal = if ($TotalCount -gt 0) { $TotalCount } else { $totalOrdered }
            $stepCounter = "Beenden $displayPosition von $displayTotal"

            if ($abortReason) {
                $reason = "nicht versucht: $abortReason"
                $skipped.Add([pscustomobject]@{ Candidate = $candidate; Reason = $reason })
                Write-Log -Level WARN -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: übersprungen ($reason)."
                )
                continue
            }

            $current = if ($freshById.ContainsKey($id)) { $freshById[$id] } else { $null }
            $currentStatus = [string] (Get-SafeProperty -InputObject $current -Name 'status')

            if ($null -eq $current -or $currentStatus -ne 'active') {
                $gone.Add($candidate)
                Write-Log -Symbol Info -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: bereits nicht mehr aktiv; es wird nichts gesendet."
                )
                continue
            }

            $currentPolicy = Get-RelationshipPolicy -Relationship $current

            if (-not (Test-TerminationEligible -Relationship $current) -or $currentPolicy.PolicyId -ne $candidate.PolicyId) {
                $reason = 'Die Beziehung hat sich seit der Rückfrage geändert (createdType oder policyId); sie wird nicht beendet.'
                $skipped.Add([pscustomobject]@{ Candidate = $candidate; Reason = $reason })
                Write-Log -Level WARN -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: übersprungen ($reason)"
                )
                continue
            }

            if ($roleInUse.Count -gt 0) {
                $remaining = @(
                    $fresh | Where-Object {
                        $otherId = [string] (Get-SafeProperty -InputObject $_ -Name 'id')

                        [string] (Get-SafeProperty -InputObject $_ -Name 'status') -eq 'active' -and
                        $otherId -ne $id -and -not $terminatedIds.Contains($otherId)
                    }
                )
                $lost = @(Get-TerminationLockout -Remaining $remaining -RoleInUse $roleInUse)

                if ($lost.Count -gt 0) {
                    $lostText = (@($lost | ForEach-Object { "'$_'" }) -join ', ')
                    $reason = (
                        'Selbstaussperrung: Nach dem Beenden gewährt keine verbleibende aktive Beziehung (Snapshot) mehr die ' +
                        "Rolle $lostText, die dieses Konto über Delegation trägt; $($remaining.Count) aktive Beziehung(en) " +
                        'bleiben. Die Beziehung wird übersprungen.'
                    )
                    $skipped.Add([pscustomobject]@{ Candidate = $candidate; Reason = $reason })
                    Write-Log -Level WARN -Indent 2 -Counter $stepCounter -Message (
                        "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: übersprungen ($reason)"
                    )
                    continue
                }
            }

            # Der Zähler steht nur einmal in der Zeile: als -Counter vor dem Text.
            Write-Log -Symbol Action -Indent 2 -Counter $stepCounter -Message (
                "${MemberFqdn}: Beende ${label}: PATCH $($script:RelationshipsEndpoint)/$id mit status = " +
                "terminated (Rolle: $($MemberSession.TerminationRoleName), Antwort: $answerText)."
            )

            try {
                Stop-GovernanceRelationship -RelationshipId $id
            }
            catch {
                $statusCode = Get-GraphStatusCode -ErrorRecord $_
                $errorInfo = Get-GraphErrorInfo -Value $_ -FallbackMessage ([string] $_.Exception.Message)
                $reason = if ($statusCode -gt 0) {
                    "PATCH abgelehnt: HTTP $statusCode, error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'"
                }
                else {
                    "PATCH nicht abgeschlossen: $(Protect-SensitiveText -Value $_.Exception.Message)"
                }
                $failed.Add([pscustomobject]@{ Candidate = $candidate; Reason = $reason })
                Write-Log -Level WARN -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: fehlgeschlagen (kein Rückfall auf beta: $reason)"
                )

                if ($statusCode -eq 0) {
                    $abortReason = 'Der Aufruf hatte keine HTTP-Antwort (Schutzschalter oder Übertragungsfehler); weitere Aufrufe würden ebenfalls scheitern.'
                }

                continue
            }

            [void] $terminatedIds.Add($id)
            Write-Log -Symbol Action -Indent 2 -Counter $stepCounter -Message (
                "${MemberFqdn}: PATCH für $label gesendet; prüfe im Master, dass die Beziehung nicht mehr aktiv ist."
            )
            $verifyParameters = @{
                RelationshipId = $id
                MasterTenantId = $MasterTenantId
                MemberTenantId = $MemberTenantId
                TimeoutSeconds = $TimeoutSeconds
            }

            try {
                $verification = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                    Confirm-RelationshipTerminated @verifyParameters
                }
            }
            catch {
                $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
                $reason = "PATCH gesendet, aber die Prüfung im Master schlug fehl: $failure"
                $failed.Add([pscustomobject]@{ Candidate = $candidate; Reason = $reason })
                Write-Log -Level WARN -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: fehlgeschlagen ($reason)"
                )
                continue
            }

            if ($verification.Terminated) {
                $terminated.Add($candidate)
                $statusText = if ($verification.Found) { "Status im Master: $($verification.Status)" } else { 'im Master nicht mehr gelistet' }
                Write-Log -Symbol Done -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: beendet ($statusText)."
                )
            }
            else {
                $reason = (
                    "PATCH gesendet, aber die Beziehung ist nach $TimeoutSeconds Sekunden im Master noch aktiv " +
                    '(Propagation-Timeout); ob sie beendet wird, ist im Master zu prüfen.'
                )
                $failed.Add([pscustomobject]@{ Candidate = $candidate; Reason = $reason })
                Write-Log -Level WARN -Indent 2 -Counter $stepCounter -Message (
                    "${MemberFqdn}: ${label}: Antwort $answerText, Ergebnis: fehlgeschlagen ($reason)"
                )
            }
        }
    }
    finally {
        $MemberSession.ForbiddenRetryRemaining = 0
    }

    return [pscustomobject]@{
        Terminated = $terminated.ToArray()
        Failed     = $failed.ToArray()
        Skipped    = $skipped.ToArray()
        Gone       = $gone.ToArray()
    }
}

function Invoke-TerminationPhase {
    <#
    .SYNOPSIS
        Führt die Phase BEENDEN am Ende eines Members in derselben Member-Sitzung aus.
    .DESCRIPTION
        Läuft erst nach Anmeldung, Rolle, Abgleich, Anlegen, Annahme und Prüfung der Requests:
          1. Gab es beim Anlegen, bei der Annahme oder bei der Prüfung der Requests Probleme (-HasPriorProblem), wird
             nichts gefragt und nichts beendet; die Kandidaten zählen als TerminationSkipped.
          2. Liest die aktiven Beziehungen des Members frisch im Master und klassifiziert erneut (Get-ReconciliationPlan,
             Get-TerminationCandidate). Angeboten werden nur Beziehungen, die weiterhin Orphan oder Empty sind; eine in
             diesem Lauf erneuerte oder angelegte Beziehung (-ExcludeRelationshipId, -ExcludePolicyId) wird nie angeboten.
          3. Unter -WhatIf: gibt die Fragen mit allen Angaben als Liste aus, fragt nichts und beendet nichts.
             Mit -Confirm:$false oder in einer nicht interaktiven Sitzung: fragt nichts, beendet nichts und protokolliert
             eine WARNING, dass Kandidaten vorliegen.
          4. Prüft vor jeder Frage die Voraussetzungen (Resolve-TerminationPrerequisite: Scope
             TenantGovernance-Relationship.ReadWrite.All im Token und die Rolle zum Beenden; dazu mindestens 5 Minuten
             Restlaufzeit beider Sitzungen). Fehlt etwas, wird nichts gefragt: Es erscheint genau eine WARNING mit Tenant,
             Konto, dem Fehlenden und der Liste der Beziehungen, die angeboten worden wären, und die Beziehungen zählen als
             TerminationSkipped (kein Fehlschlag des Members; Status bleibt Ready). Auf dem Weg über PIM wird vor der ersten
             Frage nichts aktiviert: Muss die Rolle zum Beenden aktiviert, erneuert (nur mit -RenewExpiringRole) oder per
             zweiter Anmeldung ins Token übernommen werden, geschieht das genau einmal nach der ersten richtig getippten
             Bestätigung (Complete-TerminationRole, eine zweite Anmeldung für beide Rollen). Scheitert das, erscheint
             genau eine WARNING; diese und alle folgenden Beziehungen zählen als TerminationSkipped. Scheitert eine
             Erneuerung nach dem Deaktivieren, liefert RoleFailure die Meldung, und der Member wird Failed.
          5. Stellt die Frage einzeln je Beziehung nacheinander, nie "Ja, alle": der Operator tippt die ersten 8 Zeichen
             der Beziehungs-ID (Read-TerminationAnswer, Test-TerminationConfirmation; alles andere einschließlich leer =
             Nein). Jede Entscheidung wird mit Beziehungs-ID, policyId, Templatename, Antwort und Ergebnis protokolliert.
             Eine abgelehnte Beziehung zählt als Declined und erscheint in der Zusammenfassung als "nicht beendet".
          6. Liest nach jedem Ja und vor dem PATCH die Templates der Tenant-Gruppe und die Beziehungen des Members erneut im
             Master (Select-CurrentTermination); ist die Beziehung nicht mehr derselbe Fall (etwa hat ein leeres Template
             inzwischen Rollen), wird sie nicht beendet und zählt als TerminationSkipped. Nach einem Nein wird nichts
             erneut gelesen. Beendet die bestätigten Beziehungen dann einzeln über Invoke-RelationshipTermination (PATCH
             status = terminated in v1.0, Prüfung im Master mit Backoff; Schutz vor Selbstaussperrung; Träger der
             Sitzungsrolle zuletzt).
          7. Nach der letzten Beendigung: liest die aktiven Beziehungen im Master erneut und protokolliert je beendeter
             Beziehung, welche Rollen weiterhin über aktive Beziehungen gewährt werden und welche entfallen sind
             (Write-TerminationRoleCoverage; nur anhand der Snapshots, keine Abfrage der Rollenzuweisungen im Member).
    .OUTPUTS
        PSCustomObject mit Terminated (int), Failed (Array von { Candidate; Reason }), Skipped (int), Declined (int) und
        RoleFailure (Text oder leer).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Plan,

        [object[]] $InitialCandidates = @(),

        [string[]] $ExcludeRelationshipId = @(),

        [string[]] $ExcludePolicyId = @(),

        [int] $PlannedNewCount = 0,

        [switch] $HasPriorProblem,

        [ValidateRange(1, 1440)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-ActiveSession -Session $MemberSession
    Assert-SessionKind -Kind Member -Operation 'Invoke-TerminationPhase'

    $memberFqdn = [string] $MemberSession.TenantFqdn
    $memberId = [string] $MemberSession.TenantId
    $masterId = [string] $MasterSession.TenantId
    $managed = @(Get-SafeArray -InputObject $Plan -Name 'Templates')
    $knownTemplates = @(Get-SafeArray -InputObject $Plan -Name 'KnownTemplates')
    $templatesLoaded = [bool] (
        Get-SafeProperty -InputObject $Plan -Name 'TemplatesLoaded' -Default ($managed.Count -gt 0 -or $knownTemplates.Count -gt 0)
    )

    Write-Phase -Title 'BEENDEN' -Kind Step

    $formatCandidateList = {
        param([object[]] $Items)

        @(
            foreach ($item in @($Items)) {
                "$($item.Id) ($($item.Kind), policyId '$($item.PolicyId)', Template $(Get-TerminationTemplateText -Candidate $item))"
            }
        ) -join '; '
    }

    if ($HasPriorProblem -and -not $WhatIfPreference) {
        $initialCount = @($InitialCandidates).Count
        $initialList = & $formatCandidateList $InitialCandidates
        Write-Log -Level WARN -Indent 2 -Message (
            "${memberFqdn}: Phase 2 meldet Probleme beim Anlegen, bei der Annahme oder bei der Prüfung der Requests; " +
            "es wird nichts gefragt und nichts beendet (TerminationSkipped = $initialCount): $initialList."
        )

        return [pscustomobject]@{ Terminated = 0; Failed = @(); Skipped = $initialCount; Declined = 0; RoleFailure = '' }
    }

    try {
        $freshRelationships = @(
            Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                @(Get-GovernanceRelationship -GovernedTenantId $memberId -GoverningTenantId $masterId)
            }
        )
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        $initialCount = @($InitialCandidates).Count
        $initialList = & $formatCandidateList $InitialCandidates
        Write-Log -Level WARN -Indent 2 -Message (
            "${memberFqdn}: Die aktiven Beziehungen konnten in der Phase BEENDEN im Master nicht erneut gelesen werden " +
            "($failure); es wird nichts gefragt und nichts beendet (TerminationSkipped = $initialCount): $initialList."
        )

        return [pscustomobject]@{ Terminated = 0; Failed = @(); Skipped = $initialCount; Declined = 0; RoleFailure = '' }
    }

    $reconciliationParameters = @{
        Template      = $managed
        KnownTemplate = $knownTemplates
        Relationship  = $freshRelationships
    }
    $freshReconciliation = Get-ReconciliationPlan @reconciliationParameters
    $candidateParameters = @{
        Reconciliation        = $freshReconciliation
        TemplatesLoaded       = $templatesLoaded
        ExcludeRelationshipId = $ExcludeRelationshipId
        ExcludePolicyId       = $ExcludePolicyId
    }
    $candidates = @(Get-TerminationCandidate @candidateParameters)

    if ($candidates.Count -eq 0) {
        Write-Log -Symbol Info -Indent 2 -Message (
            "${memberFqdn}: Nach dem erneuten Lesen der aktiven Beziehungen liegt keine zu beendende Beziehung (Orphan oder Empty) mehr vor."
        )

        return [pscustomobject]@{ Terminated = 0; Failed = @(); Skipped = 0; Declined = 0; RoleFailure = '' }
    }

    $candidateListText = & $formatCandidateList $candidates
    $mode = Get-TerminationPromptMode

    if ($mode -eq 'WhatIf') {
        $roleInUse = @(Get-DelegatedRoleInUse -Session $MemberSession)
        $totalCandidates = $candidates.Count
        $position = 0

        foreach ($candidate in $candidates) {
            $position++
            $contextParameters = @{
                Candidate           = $candidate
                Position            = $position
                Total               = $totalCandidates
                MemberFqdn          = $memberFqdn
                MemberTenantId      = $memberId
                ActiveRelationships = $freshRelationships
                ExcludedIds         = @()
                RoleInUse           = $roleInUse
                PlannedNewCount     = $PlannedNewCount
            }
            $promptContext = Get-TerminationPromptContext @contextParameters

            foreach ($detailLine in @($promptContext.Detail)) {
                Write-Log -Indent 2 -Message "WhatIf: ${memberFqdn}: $detailLine"
            }

            Write-Log -Indent 2 -Message "WhatIf: ${memberFqdn}: $($promptContext.Prompt)"
        }

        Write-Log -Symbol Info -Indent 2 -Message (
            "WhatIf: ${memberFqdn}: $($candidates.Count) Frage(n) zum Beenden aufgelistet; es wird nichts gefragt, " +
            'nichts gesendet und nichts beendet.'
        )

        return [pscustomobject]@{ Terminated = 0; Failed = @(); Skipped = 0; Declined = 0; RoleFailure = '' }
    }

    if ($mode -eq 'ConfirmOff' -or $mode -eq 'NonInteractive') {
        $reason = if ($mode -eq 'ConfirmOff') {
            'Mit -Confirm:$false wird nicht nachgefragt'
        }
        else {
            'Die Sitzung ist nicht interaktiv; es wird nicht nachgefragt'
        }
        Write-Log -Level WARN -Indent 2 -Message (
            "${memberFqdn}: Es wurden $($candidates.Count) verwaiste oder leere Beziehung(en) zum Beenden festgestellt: " +
            "$candidateListText. $reason, und nichts wird beendet."
        )

        return [pscustomobject]@{ Terminated = 0; Failed = @(); Skipped = 0; Declined = 0; RoleFailure = '' }
    }

    # Voraussetzungen vor jeder Frage prüfen: Scope im Token, Rolle zum Beenden und Restlaufzeit der Sitzungen. Muss die
    # Rolle zum Beenden erst aktiviert, erneuert oder per zweiter Anmeldung übernommen werden (Pending), geschieht das erst
    # nach der ersten richtig getippten Bestätigung.
    $prerequisite = Resolve-TerminationPrerequisite -Session $MemberSession -RenewExpiringRole:$RenewExpiringRole
    $pendingRole = Get-SafeProperty -InputObject $prerequisite -Name 'Pending'
    $missingReasons = [System.Collections.Generic.List[string]]::new()

    foreach ($missingItem in @($prerequisite.Missing)) {
        $missingReasons.Add([string] $missingItem)
    }

    if ($prerequisite.Ready) {
        try {
            $memberLifetimeParameters = @{
                Session        = $MemberSession
                MinimumMinutes = $script:Phase2MinimumMinutes
            }

            if ($null -eq $pendingRole) {
                $memberLifetimeParameters.IncludeTerminationRole = $true
            }

            $null = Assert-SessionLifetime @memberLifetimeParameters
            $null = Assert-SessionLifetime -Session $MasterSession -MinimumMinutes $script:Phase2MinimumMinutes
        }
        catch {
            $missingReasons.Add(([string] $_.Exception.Message).Trim())
        }
    }

    $accountText = if ([string]::IsNullOrWhiteSpace([string] $MemberSession.Account)) {
        '(unbekannt)'
    }
    else {
        [string] $MemberSession.Account
    }

    if ($missingReasons.Count -gt 0) {
        Write-Log -Level WARN -Indent 2 -Message (
            "Voraussetzung zum Beenden nicht erfüllt im Tenant '$memberFqdn' ($memberId) für das Konto '$accountText': " +
            "Es fehlt: $($missingReasons -join '; '). Es wird nichts gefragt und nichts beendet " +
            "(Ergebnis: TerminationSkipped = $($candidates.Count)). Angeboten worden wären: $candidateListText."
        )

        return [pscustomobject]@{ Terminated = 0; Failed = @(); Skipped = $candidates.Count; Declined = 0; RoleFailure = '' }
    }

    $completionParameters = @{
        Session                  = $MemberSession
        Justification            = $RoleActivationJustification
        TicketNumber             = $RoleActivationTicketNumber
        TicketSystem             = $RoleActivationTicketSystem
        ActivationTimeoutSeconds = [Math]::Min(120, $TimeoutSeconds)
    }

    if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
        $completionParameters.DurationMinutes = $RoleActivationDurationMinutes
    }

    $roleInUse = @(Get-DelegatedRoleInUse -Session $MemberSession)
    $confirmedCarriers = [System.Collections.Generic.List[object]]::new()
    $terminatedResults = [System.Collections.Generic.List[object]]::new()
    $failedResults = [System.Collections.Generic.List[object]]::new()
    $skippedResults = [System.Collections.Generic.List[object]]::new()
    $declinedResults = [System.Collections.Generic.List[string]]::new()
    $roleSkipped = 0
    $roleFailure = ''
    $style = Get-ConsoleStyle
    $totalCandidates = $candidates.Count
    $position = 0
    $executeConfirmed = {
        param(
            [Parameter(Mandatory)]
            [object] $Entry,

            [Parameter(Mandatory)]
            [int] $CandidatePosition
        )

        # Nach dem Ja und vor dem PATCH: Templates und Beziehungen im Master erneut lesen; ein geänderter Fall wird nicht
        # beendet (TerminationSkipped). Nach einem Nein wird nichts erneut gelesen.
        $selectionParameters = @{
            Confirmed      = @($Entry)
            MasterSession  = $MasterSession
            Prefix         = [string] (Get-SafeProperty -InputObject $Plan -Name 'Prefix' -Default '')
            MasterTenantId = $masterId
            MemberTenantId = $memberId
            MemberFqdn     = $memberFqdn
        }
        $selection = Select-CurrentTermination @selectionParameters

        foreach ($skippedSelection in @($selection.Skipped)) {
            $skippedResults.Add($skippedSelection)
        }

        if (@($selection.Proceed).Count -eq 0) {
            return
        }

        # Der Master zeigt eine eben beendete Beziehung womöglich noch als aktiv (Propagation); für den Schutz vor
        # Selbstaussperrung zählt sie nicht mehr.
        $currentRelationships = @($selection.Relationship)

        foreach ($currentRelationship in $currentRelationships) {
            $currentId = [string] (Get-SafeProperty -InputObject $currentRelationship -Name 'id')

            if (@($terminatedResults | Where-Object { [string] $_.Id -eq $currentId }).Count -gt 0) {
                Set-PlanValue -Plan $currentRelationship -Name 'status' -Value 'terminated'
            }
        }

        $executionParameters = @{
            MemberSession     = $MemberSession
            MasterSession     = $MasterSession
            Confirmed         = @($selection.Proceed)
            MasterTenantId    = $masterId
            MemberTenantId    = $memberId
            MemberFqdn        = $memberFqdn
            TimeoutSeconds    = $TimeoutSeconds
            FreshRelationship = $currentRelationships
            PositionOffset    = $CandidatePosition - 1
            TotalCount        = $totalCandidates
        }
        $execution = Invoke-RelationshipTermination @executionParameters

        foreach ($terminatedCandidate in @($execution.Terminated)) {
            $terminatedResults.Add($terminatedCandidate)
            $terminatedRelationship = $freshRelationships |
                Where-Object { [string] (Get-SafeProperty -InputObject $_ -Name 'id') -eq [string] $terminatedCandidate.Id } |
                Select-Object -First 1

            if ($null -ne $terminatedRelationship) {
                Set-PlanValue -Plan $terminatedRelationship -Name 'status' -Value 'terminated'
            }
        }

        foreach ($failedCandidate in @($execution.Failed)) {
            $failedResults.Add($failedCandidate)
        }

        foreach ($skippedCandidate in @($execution.Skipped)) {
            $skippedResults.Add($skippedCandidate)
        }
    }

    foreach ($candidate in $candidates) {
        $position++
        $contextParameters = @{
            Candidate           = $candidate
            Position            = $position
            Total               = $totalCandidates
            MemberFqdn          = $memberFqdn
            MemberTenantId      = $memberId
            ActiveRelationships = $freshRelationships
            ExcludedIds         = @()
            RoleInUse           = $roleInUse
            PlannedNewCount     = 0
        }
        $promptContext = Get-TerminationPromptContext @contextParameters
        # Die Detailzeilen ausdrücklich als Array: Eine einzelne Zeile als [string] würde sonst zeichenweise indiziert.
        $detailLines = @($promptContext.Detail)
        $boxParameters = @{
            Title   = "Beenden $position von $totalCandidates"
            Row     = @($promptContext.BoxRows)
            Style   = $style
            Padding = 2 + 2 * 2
        }
        $box = Get-ConsoleBox @boxParameters

        Write-Log -ConsoleLine $box.Segment -Message "${memberFqdn}: $($detailLines[0])"

        for ($detailIndex = 1; $detailIndex -lt $detailLines.Count; $detailIndex++) {
            Write-Log -Detail -Message "${memberFqdn}: $($detailLines[$detailIndex])"
        }

        Write-Log -Symbol Wait -Indent 2 -Message "${memberFqdn}: $($promptContext.Prompt)"
        $answerParameters = @{
            RelationshipId = [string] $candidate.Id
            ExpectedInput  = [string] $promptContext.ExpectedInput
            Prompt         = [string] $promptContext.Prompt
            Detail         = $detailLines
        }
        $rawTyped = Read-TerminationAnswer @answerParameters
        $safeTyped = Protect-SensitiveText -Value $rawTyped
        $shownTyped = if ([string]::IsNullOrEmpty($safeTyped)) { '(leer)' } else { "'$safeTyped'" }

        if (Test-TerminationConfirmation -TypedInput $rawTyped -ExpectedInput $promptContext.ExpectedInput) {
            $candidate.Decision = 'Confirmed'
            $confirmedEntry = [pscustomobject]@{
                    Candidate = $candidate
                    Answer    = $shownTyped
                }
            Write-Log -Symbol Info -Indent 2 -Message (
                "${memberFqdn}: $(Get-TerminationLabel -Candidate $candidate): Eingabe $shownTyped stimmt mit " +
                "'$($promptContext.ExpectedInput)' überein — Antwort: Ja, Ergebnis: zum Beenden bestätigt."
            )

            # Erst jetzt (erste richtige Bestätigung) wird die Rolle zum Beenden aktiviert, erneuert oder übernommen.
            if ($null -ne $pendingRole) {
                $completion = Complete-TerminationRole -Pending $pendingRole @completionParameters
                $pendingRole = $null
                $completionProblem = if ($completion.Ready) { '' } else { [string] $completion.Missing }

                if ($completion.Ready) {
                    try {
                        $null = Assert-SessionLifetime -Session $MemberSession -MinimumMinutes $script:Phase2MinimumMinutes -IncludeTerminationRole
                    }
                    catch {
                        $completionProblem = ([string] $_.Exception.Message).Trim()
                    }
                }

                if ($completionProblem) {
                    $candidate.Decision = 'Skipped'
                    $notTerminated = @($candidates | Select-Object -Skip ($position - 1))
                    $roleSkipped = $notTerminated.Count
                    $notTerminatedText = & $formatCandidateList $notTerminated

                    if ($completion.Fatal) {
                        $roleFailure = $completionProblem
                        Write-Log -Level ERROR -Indent 2 -Message (
                            "${memberFqdn}: $completionProblem. Es wird nichts mehr gefragt und nichts beendet " +
                            "(Ergebnis: TerminationSkipped = $roleSkipped). Nicht beendet: $notTerminatedText."
                        )
                    }
                    else {
                        Write-Log -Level WARN -Indent 2 -Message (
                            "Voraussetzung zum Beenden nicht erfüllt im Tenant '$memberFqdn' ($memberId) für das Konto " +
                            "'$accountText': Es fehlt: $completionProblem. Es wird nichts mehr gefragt und nichts beendet " +
                            "(Ergebnis: TerminationSkipped = $roleSkipped). Nicht beendet: $notTerminatedText."
                        )
                    }

                    break
                }
            }

            if ($promptContext.IsCarrier) {
                $confirmedCarriers.Add([pscustomobject]@{
                        Entry    = $confirmedEntry
                        Position = $position
                    })
            }
            else {
                & $executeConfirmed $confirmedEntry $position
            }
        }
        else {
            $candidate.Decision = 'Declined'
            $declinedLabel = Get-TerminationLabel -Candidate $candidate
            $declinedResults.Add($declinedLabel)

            if (-not $script:DeclinedTerminations.ContainsKey($memberFqdn)) {
                $script:DeclinedTerminations[$memberFqdn] = [System.Collections.Generic.List[string]]::new()
            }

            $script:DeclinedTerminations[$memberFqdn].Add($declinedLabel)
            Write-Log -Symbol Info -Indent 2 -Message (
                "${memberFqdn}: ${declinedLabel}: Eingabe $shownTyped (erwartet: " +
                "'$($promptContext.ExpectedInput)') — Antwort: Nein, Ergebnis: nicht beendet; die Beziehung bleibt aktiv."
            )
        }
    }

    foreach ($carrier in $confirmedCarriers) {
        & $executeConfirmed $carrier.Entry $carrier.Position
    }

    if ($terminatedResults.Count -gt 0) {
        $coverageParameters = @{
            MasterSession  = $MasterSession
            MemberFqdn     = $memberFqdn
            MemberTenantId = $memberId
            MasterTenantId = $masterId
            Terminated     = $terminatedResults.ToArray()
        }
        Write-TerminationRoleCoverage @coverageParameters
    }

    return [pscustomobject]@{
        Terminated  = $terminatedResults.Count
        Failed      = $failedResults.ToArray()
        Skipped     = $skippedResults.Count + $roleSkipped
        Declined    = $declinedResults.Count
        RoleFailure = $roleFailure
    }
}

function Write-TerminationRoleCoverage {
    <#
    .SYNOPSIS
        Protokolliert nach dem Beenden je beendeter Beziehung, welche Rollen weiterhin gewährt werden und welche entfallen.
    .DESCRIPTION
        Liest die Beziehungen des Members im Master erneut (Get-GovernanceRelationship) und vergleicht den Snapshot jeder
        beendeten Beziehung mit den Snapshots der verbleibenden aktiven Beziehungen (Get-SnapshotRoleCoverage). Die
        Prüfung beruht nur auf den Snapshots; die Rollenzuweisungen im Member liest das Skript nicht, und die Zeile sagt
        das. Scheitert das Lesen, erscheint nur eine WARNING; das Ergebnis des Members ändert sich nicht.
    .PARAMETER Terminated
        Die beendeten Kandidaten (Get-TerminationCandidate) mit ihrer Beziehung.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [Parameter(Mandatory)]
        [string] $MemberTenantId,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [object[]] $Terminated = @()
    )

    try {
        $relationships = @(
            Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                @(Get-GovernanceRelationship -GovernedTenantId $MemberTenantId -GoverningTenantId $MasterTenantId)
            }
        )
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        Write-Log -Level WARN -Indent 2 -Message (
            "${MemberFqdn}: Prüfung nach dem Beenden: Die aktiven Beziehungen konnten im Master nicht erneut gelesen " +
            "werden ($failure); welche Rollen weiterhin gewährt werden, ist nicht ermittelt."
        )

        return
    }

    $terminatedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($candidate in @($Terminated)) {
        [void] $terminatedIds.Add([string] $candidate.Id)
    }

    # Eine gerade beendete Beziehung zählt nie als verbleibend, auch wenn der Master sie noch als aktiv zeigt.
    $remainingActive = @(
        $relationships | Where-Object {
            $null -ne $_ -and
            [string] (Get-SafeProperty -InputObject $_ -Name 'status') -eq 'active' -and
            -not $terminatedIds.Contains([string] (Get-SafeProperty -InputObject $_ -Name 'id'))
        }
    )

    foreach ($candidate in @($Terminated)) {
        $coverageParameters = @{
            Relationship     = $candidate.Relationship
            RemainingActive  = $remainingActive
            FallbackRoleName = @(Get-SafeArray -InputObject $candidate -Name 'RoleNames')
        }
        $coverage = Get-SnapshotRoleCoverage @coverageParameters
        $keptText = if ($coverage.Kept.Count -gt 0) { $coverage.Kept -join ', ' } else { 'keine' }
        $droppedText = if ($coverage.Dropped.Count -gt 0) { $coverage.Dropped -join ', ' } else { 'keine' }
        Write-Log -Symbol Info -Indent 2 -Message (
            "${MemberFqdn}: Nach dem Beenden von $(Get-TerminationLabel -Candidate $candidate) (Prüfung anhand der " +
            'Snapshots der verbleibenden aktiven Beziehungen, keine Abfrage der Rollenzuweisungen im Member): Rollen, ' +
            "die weiterhin über aktive Beziehungen gewährt werden: $keptText. Rollen, die entfallen sind: $droppedText."
        )
    }
}

function Format-Phase2Count {
    <#
    .SYNOPSIS
        Formatiert die Zählwerte von Phase 2 für Meldungen.
    .DESCRIPTION
        Terminated, TerminationFailed und TerminationSkipped erscheinen nur, wenn mindestens einer der Werte zum Beenden
        (einschließlich TerminationDeclined) größer 0 ist; TerminationDeclined erscheint nur, wenn er größer 0 ist.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Count
    )

    $terminated = [int] (Get-SafeProperty -InputObject $Count -Name 'Terminated' -Default 0)
    $terminationFailed = [int] (Get-SafeProperty -InputObject $Count -Name 'TerminationFailed' -Default 0)
    $terminationSkipped = [int] (Get-SafeProperty -InputObject $Count -Name 'TerminationSkipped' -Default 0)
    $terminationDeclined = [int] (Get-SafeProperty -InputObject $Count -Name 'TerminationDeclined' -Default 0)
    $text = (
        "Created $($Count.Created), Renewed $($Count.Renewed), Current $($Count.Current), Pending $($Count.Pending), " +
        "Orphans $($Count.Orphans), Empty $($Count.Empty)"
    )

    if ($terminated + $terminationFailed + $terminationSkipped + $terminationDeclined -gt 0) {
        $text += ", Terminated $terminated, TerminationFailed $terminationFailed, TerminationSkipped $terminationSkipped"
    }

    if ($terminationDeclined -gt 0) {
        $text += ", TerminationDeclined $terminationDeclined"
    }

    return $text
}

function New-Phase2Result {
    <#
    .SYNOPSIS
        Erzeugt das Ergebnis von Phase 2 für einen Member: Status, Meldung und Zählwerte.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Ready', 'Failed', 'Planned')]
        [string] $Status,

        [Parameter(Mandatory)]
        [string] $Message,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Count
    )

    return [pscustomobject]@{
        Status             = $Status
        Message            = $Message
        Created            = [int] $Count.Created
        Renewed            = [int] $Count.Renewed
        Current            = [int] $Count.Current
        Pending            = [int] $Count.Pending
        Orphans            = [int] $Count.Orphans
        Empty              = [int] $Count.Empty
        Terminated         = [int] (Get-SafeProperty -InputObject $Count -Name 'Terminated' -Default 0)
        TerminationFailed  = [int] (Get-SafeProperty -InputObject $Count -Name 'TerminationFailed' -Default 0)
        TerminationSkipped = [int] (Get-SafeProperty -InputObject $Count -Name 'TerminationSkipped' -Default 0)
        TerminationDeclined = [int] (Get-SafeProperty -InputObject $Count -Name 'TerminationDeclined' -Default 0)
    }
}

function Invoke-MemberPhase2 {
    <#
    .SYNOPSIS
        Phase 2 in der offenen Member-Sitzung: Abgleich, Requests anlegen, annehmen, prüfen und zuletzt BEENDEN.
    .DESCRIPTION
        Der Aufruf gehört in Use-GovernanceSession mit der Member-Sitzung (Aufruf aus Invoke-MemberPhase1, in beiden
        Modi, bei onboarding nach der bestätigten Einladung). Grundlage sind die verwalteten Templates des Members aus
        der Template-Ermittlung ($Plan.Templates) bzw. die gelesene Template-Liste ($Plan.TemplatesLoaded); ohne sie
        (kein -ConfigurationPath) entfällt Phase 2 und die Funktion liefert $null. Ablauf:
          1. Master (verschachtelte Master-Sitzung): die Beziehungen des Members und seine offenen Requests lesen.
          2. Abgleich (Get-ReconciliationPlan) und Ausgabe (Write-ReconciliationReport): Missing, Stale, Current,
             PendingRequest sowie Orphan, Empty und OtherGroup. Orphan und Empty erscheinen als WARNING; hier wird keine
             Frage gestellt und keine Antwort gesammelt. Ein leeres Template wird nie erneuert, sondern zum Beenden
             angeboten.
          3. Ein offener Request zu einem Template wird nicht doppelt angelegt und nicht angenommen (angenommen werden
             nur Requests, die dieser Lauf angelegt hat); der Member ist dann Failed.
          4. Unter -WhatIf: nennt, welche Requests gesendet würden, und listet in der Phase BEENDEN die Fragen zum
             Beenden auf, ohne zu fragen oder zu senden.
          5. Vor dem ersten Schreibzugriff müssen beide Sitzungen noch mindestens 5 Minuten gelten.
          6. Master: je Missing oder Stale ein Request (Invoke-RequestCreation: v1.0, einmaliger Rückfall auf beta).
          7. Member: die angelegten Requests auflisten, über Request-ID und policyId zuordnen, den Snapshot anzeigen und
             annehmen (Invoke-RequestAcceptance; mit Rückfrage je Request, außer mit -Confirm:$false).
          8. Master: die Beziehungen lesen, bis zu jedem angenommenen Request eine aktive Beziehung mit der erwarteten
             policyId und Version besteht (Confirm-AcceptedRelationship; Backoff, Zeitlimit -TimeoutSeconds).
          9. Zuletzt die Phase BEENDEN (Invoke-TerminationPhase), wenn der Abgleich Kandidaten (Orphan oder Empty)
             ergeben hat: aktive Beziehungen erneut lesen und neu klassifizieren (in diesem Lauf erneuerte oder angelegte
             Beziehungen werden nie angeboten), zuerst Voraussetzungen prüfen (Scope und Rolle; fehlt etwas: genau eine
             WARNING, keine Frage, Status bleibt Ready mit TerminationSkipped), dann einzeln je Beziehung mit getippter
             8-Zeichen-Bestätigung fragen und zuletzt einzeln PATCH status = terminated senden und im Master prüfen. Auf
             dem Weg über PIM wird die Rolle zum Beenden erst nach der ersten richtigen Bestätigung aktiviert oder (mit
             -RenewExpiringRole) erneuert. Eine abgelehnte Beziehung zählt als TerminationDeclined; der Member bleibt Ready.
        Failed wird der Member nur, wenn ein Request, die Annahme oder die Prüfung fehlschlug, wenn ein Beenden
        versucht wurde und der PATCH oder seine Prüfung fehlschlug, oder wenn die Rolle zum Beenden deaktiviert und nicht
        wieder aktiviert wurde ('Rolle deaktiviert, Neuaktivierung fehlgeschlagen').
    .PARAMETER Plan
        Der Plan des Members (Get-MemberPlan) mit den Templates und allen bekannten Templates des Masters.
    .PARAMETER RenewExpiringRole
        Erlaubt in der Phase BEENDEN die Erneuerung einer bald ablaufenden, per PIM aktivierten Rolle zum Beenden.
    .OUTPUTS
        PSCustomObject mit Status (Ready, Failed, Planned), Message, Created, Renewed, Current, Pending, Orphans, Empty,
        Terminated, TerminationFailed, TerminationSkipped und TerminationDeclined; $null, wenn Phase 2 für diesen Member
        entfällt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [ValidateRange(1, 1440)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole
    )

    Assert-ActiveSession -Session $MemberSession

    $managed = @(Get-SafeArray -InputObject $Plan -Name 'Templates')
    $knownTemplates = @(Get-SafeArray -InputObject $Plan -Name 'KnownTemplates')
    $templatesLoaded = [bool] (
        Get-SafeProperty -InputObject $Plan -Name 'TemplatesLoaded' -Default ($managed.Count -gt 0 -or $knownTemplates.Count -gt 0)
    )

    if ($managed.Count -eq 0 -and -not $templatesLoaded) {
        return $null
    }

    $memberFqdn = [string] $MemberSession.TenantFqdn
    $memberId = [string] $MemberSession.TenantId
    $masterId = [string] $MasterSession.TenantId
    $problems = [System.Collections.Generic.List[string]]::new()
    $totals = [ordered]@{
        Created = 0; Renewed = 0; Current = 0; Pending = 0; Orphans = 0; Empty = 0
        Terminated = 0; TerminationFailed = 0; TerminationSkipped = 0; TerminationDeclined = 0
    }

    Write-Log -Detail -Message "${memberFqdn}: Phase 2 (Abgleich, Request und Annahme) mit $($managed.Count) verwalteten Templates."

    try {
        $read = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            [pscustomobject]@{
                Relationship = @(Get-GovernanceRelationship -GovernedTenantId $memberId -GoverningTenantId $masterId)
                Request      = @(Get-GovernanceRequest -Kind Master -GoverningTenantId $masterId -GovernedTenantId $memberId -PendingOnly)
            }
        }
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage

        throw "Die Beziehungen und offenen Requests des Members konnten im Master nicht gelesen werden: $failure"
    }

    $reconciliationParameters = @{
        Template      = $managed
        KnownTemplate = $knownTemplates
        Relationship  = @($read.Relationship)
        Request       = @($read.Request)
    }
    $reconciliation = Get-ReconciliationPlan @reconciliationParameters
    Write-Phase -Title 'ABGLEICH' -Kind Step
    Write-ReconciliationReport -Member $memberFqdn -Reconciliation $reconciliation -TemplatesLoaded $templatesLoaded

    $work = @($reconciliation.Work)
    $initialCandidates = @(Get-TerminationCandidate -Reconciliation $reconciliation -TemplatesLoaded $templatesLoaded)
    $totals.Current = @($reconciliation.Current).Count
    $totals.Pending = @($reconciliation.PendingRequest).Count
    $totals.Orphans = @($reconciliation.Orphan).Count
    $totals.Empty = @($reconciliation.Empty).Count

    if ($totals.Pending -gt 0) {
        $pendingNames = @(
            $reconciliation.PendingRequest | ForEach-Object { "'$($_.Template.DisplayName)' (Request $($_.Request.Id))" }
        ) -join ', '
        $problems.Add(
            "Für $($totals.Pending) Template(s) liegt bereits ein offener Request vor: $pendingNames. Er wird weder " +
            'erneut angelegt noch angenommen; bitte im Member annehmen oder ablehnen (oder ablaufen lassen) und den Lauf ' +
            'wiederholen.'
        )
    }

    if ($WhatIfPreference) {
        if ($work.Count -eq 0) {
            Write-Log -Message "WhatIf: ${memberFqdn}: Es ist kein Request zu senden."
        }
        else {
            Write-Log -Message "WhatIf: ${memberFqdn}: $($work.Count) Request(s) würden im Master angelegt; es wird nichts gesendet:"

            foreach ($item in $work) {
                Write-Log -Message (
                    "WhatIf:   POST $($script:RequestsEndpoint) mit governedTenantId $memberId und " +
                    "tenantGovernancePolicyTemplate@odata.bind $($script:PolicyTemplatesEndpoint)/$($item.Template.Id) " +
                    "(Template '$($item.Template.DisplayName)', Version $(Get-VersionText -Value $item.Template.Version), " +
                    "$($item.Kind))."
                )
            }

            Write-Log -Message (
                'WhatIf:   Danach würde jeder Request im Member angenommen (PATCH status = accepted; mit Rückfrage je ' +
                'Request, außer mit -Confirm:$false) und die Beziehung im Master bis zum Status active geprüft.'
            )
        }

        if ($initialCandidates.Count -gt 0) {
            $whatIfTerminationParameters = @{
                MemberSession                 = $MemberSession
                MasterSession                 = $MasterSession
                Plan                          = $Plan
                InitialCandidates             = $initialCandidates
                PlannedNewCount               = @($reconciliation.Missing).Count
                RoleActivationJustification   = $RoleActivationJustification
                RoleActivationTicketNumber    = $RoleActivationTicketNumber
                RoleActivationTicketSystem    = $RoleActivationTicketSystem
                RenewExpiringRole             = $RenewExpiringRole
                TimeoutSeconds                = $TimeoutSeconds
            }

            if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
                $whatIfTerminationParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
            }

            $null = Invoke-TerminationPhase @whatIfTerminationParameters
        }

        $summary = Format-Phase2Count -Count $totals

        if ($problems.Count -gt 0) {
            $message = 'Phase 2 unvollständig: ' + ($problems -join ' ') + " ($summary)"
            $status = 'Failed'
        }
        elseif ($work.Count -gt 0) {
            $message = "WhatIf (Phase 2): $($work.Count) Request(s) würden angelegt und angenommen; es wurde nichts gesendet ($summary)."
            $status = 'Planned'
        }
        else {
            $message = "Phase 2 (WhatIf): Es ist nichts zu senden ($summary)."
            $status = 'Ready'
        }

        return New-Phase2Result -Status $status -Message $message -Count $totals
    }

    $renewedRelationshipIds = [System.Collections.Generic.List[string]]::new()
    $renewedPolicyIds = [System.Collections.Generic.List[string]]::new()
    $canWrite = $work.Count -gt 0

    if ($canWrite) {
        # Tokens werden nicht erneuert: Beide Sitzungen müssen für Anlegen, Annahme und Prüfung noch lange genug gelten.
        try {
            $null = Assert-SessionLifetime -Session $MemberSession -MinimumMinutes $script:Phase2MinimumMinutes
            $null = Assert-SessionLifetime -Session $MasterSession -MinimumMinutes $script:Phase2MinimumMinutes
        }
        catch {
            $problems.Add("$($_.Exception.Message) Es wurde kein Request angelegt.")
            $canWrite = $false
        }
    }

    if ($canWrite) {
        $creationParameters = @{
            Work           = $work
            MasterTenantId = $masterId
            MemberTenantId = $memberId
            MemberFqdn     = $memberFqdn
        }
        Write-Phase -Title 'REQUESTS' -Kind Step
        $creation = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            Invoke-RequestCreation @creationParameters
        }
        $totals.Current = $totals.Current + $creation.Current

        foreach ($problem in @($creation.Problems)) {
            $problems.Add([string] $problem)
        }

        $sent = @($creation.Sent)

        if ($sent.Count -gt 0) {
            $acceptanceParameters = @{
                Sent           = $sent
                MasterTenantId = $masterId
                MemberTenantId = $memberId
                MemberFqdn     = $memberFqdn
                TimeoutSeconds = $TimeoutSeconds
            }
            Write-Phase -Title 'ANNAHME' -Kind Step
            $acceptance = Invoke-RequestAcceptance @acceptanceParameters
            $totals.Pending = $totals.Pending + $acceptance.Pending

            foreach ($problem in @($acceptance.Problems)) {
                $problems.Add([string] $problem)
            }

            $accepted = @($acceptance.Accepted)
            $verified = @()
            $unverified = @()

            foreach ($acceptedEntry in $accepted) {
                $acceptedPolicyId = [string] $acceptedEntry.Template.Id

                if ($acceptedPolicyId) {
                    $renewedPolicyIds.Add($acceptedPolicyId)
                }

                $workMatch = $work |
                    Where-Object { [string] $_.Template.Id -eq $acceptedPolicyId -and $null -ne $_.Relationship } |
                    Select-Object -First 1

                if ($null -ne $workMatch) {
                    $existingRelId = [string] (Get-SafeProperty -InputObject $workMatch.Relationship -Name 'id')

                    if ($existingRelId) {
                        $renewedRelationshipIds.Add($existingRelId)
                    }
                }
            }

            if ($accepted.Count -gt 0) {
                $confirmParameters = @{
                    Accepted       = $accepted
                    MasterTenantId = $masterId
                    MemberTenantId = $memberId
                    TimeoutSeconds = $TimeoutSeconds
                }

                Write-Phase -Title 'PRÜFUNG' -Kind Step

                try {
                    $confirmation = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
                        Confirm-AcceptedRelationship @confirmParameters
                    }
                    $verified = @($confirmation.Verified)
                    $unverified = @($confirmation.Unverified)
                }
                catch {
                    $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
                    $problems.Add(
                        "Die Beziehungen konnten im Master nicht geprüft werden: $failure $($accepted.Count) angenommene(r) " +
                        'Request(s) sind unbestätigt.'
                    )
                }
            }

            $verifiedPosition = 0

            foreach ($entry in $verified) {
                $verifiedPosition++

                if ($entry.Kind -eq 'Stale') {
                    $totals.Renewed = $totals.Renewed + 1
                    # Nach einer Erneuerung heißt es nur "aktiv (Version v)"; das Wort Stale beschreibt den Zustand davor.
                    $kindText = ''
                }
                else {
                    $totals.Created = $totals.Created + 1
                    $kindText = ", $($entry.Kind)"
                }

                $verifiedParameters = @{
                    Symbol  = 'Done'
                    Indent  = 2
                    Counter = "Template $verifiedPosition von $($verified.Count)"
                    Message = (
                        "${memberFqdn}: Beziehung zum Template '$($entry.Template.DisplayName)' ist aktiv (Version " +
                        "$(Get-VersionText -Value $entry.ExpectedVersion)$kindText)."
                    )
                }
                Write-Log @verifiedParameters
            }

            foreach ($entry in $unverified) {
                $problems.Add(
                    "Die Beziehung zum Template '$($entry.Template.DisplayName)' ist nach $TimeoutSeconds Sekunden nicht " +
                    "aktiv mit der Version $(Get-VersionText -Value $entry.ExpectedVersion) sichtbar " +
                    '(Propagation-Timeout); der Request wurde angenommen.'
                )
            }
        }
    }

    # Phase BEENDEN: erst nach Anmeldung, Rolle, Abgleich, Anlegen, Annahme und Prüfung in derselben Member-Sitzung.
    if ($initialCandidates.Count -gt 0) {
        $terminationPhaseParameters = @{
            MemberSession               = $MemberSession
            MasterSession               = $MasterSession
            Plan                        = $Plan
            InitialCandidates           = $initialCandidates
            ExcludeRelationshipId       = $renewedRelationshipIds.ToArray()
            ExcludePolicyId             = $renewedPolicyIds.ToArray()
            HasPriorProblem             = ($problems.Count -gt 0)
            RoleActivationJustification = $RoleActivationJustification
            RoleActivationTicketNumber  = $RoleActivationTicketNumber
            RoleActivationTicketSystem  = $RoleActivationTicketSystem
            RenewExpiringRole           = $RenewExpiringRole
            TimeoutSeconds              = $TimeoutSeconds
        }

        if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
            $terminationPhaseParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
        }

        $terminationOutcome = Invoke-TerminationPhase @terminationPhaseParameters
        $totals.Terminated = [int] $terminationOutcome.Terminated
        $totals.TerminationSkipped = [int] $terminationOutcome.Skipped
        $totals.TerminationDeclined = [int] (Get-SafeProperty -InputObject $terminationOutcome -Name 'Declined' -Default 0)
        $terminationFailures = @($terminationOutcome.Failed)
        $totals.TerminationFailed = $terminationFailures.Count
        $roleFailureText = [string] (Get-SafeProperty -InputObject $terminationOutcome -Name 'RoleFailure' -Default '')

        if ($roleFailureText) {
            # Die Rolle zum Beenden wurde deaktiviert und nicht wieder aktiviert: wie bei der Rolle des Members ein Fehlschlag.
            $problems.Add("$roleFailureText Es wurde keine Beziehung beendet.")
        }

        if ($terminationFailures.Count -gt 0) {
            $failureText = (
                @($terminationFailures | ForEach-Object { "$($_.Candidate.Id) ($($_.Reason))" }) -join '; '
            )
            $problems.Add(
                "Das Beenden ist für $($terminationFailures.Count) Beziehung(en) fehlgeschlagen: $failureText Angelegte " +
                'und angenommene Requests bleiben bestehen.'
            )
        }
    }

    if ($problems.Count -eq 0 -and $managed.Count -eq 0) {
        $noTemplatesPlanMessage = [string] (Get-SafeProperty -InputObject $Plan -Name 'NoTemplatesMessage' -Default '')

        # Eine abgelehnte Beziehung ist kein Fehlschlag; ohne Templates und ohne Beenden bleibt der Member aber Failed.
        if ($totals.Terminated -eq 0 -and $totals.TerminationSkipped -eq 0 -and $noTemplatesPlanMessage) {
            $problems.Add($noTemplatesPlanMessage)
        }
    }

    $summary = Format-Phase2Count -Count $totals

    if ($problems.Count -eq 0 -and $managed.Count -eq 0) {
        # Eine Tenant-Gruppe ohne Templates ist Ready mit WARNING, wenn das Beenden gelang oder wegen fehlender Voraussetzung übersprungen wurde.
        $group = [string] (Get-SafeProperty -InputObject $Plan -Name 'Group' -Default '')
        $prefix = [string] (Get-SafeProperty -InputObject $Plan -Name 'Prefix' -Default '')
        $noTemplates = "Die Tenant-Gruppe $group (Präfix $prefix) hat keine Templates; es wurde nichts angelegt."
        Write-Log -Level WARN -Message "${memberFqdn}: $noTemplates"
        $message = "Phase 2 abgeschlossen: $noTemplates $($totals.Terminated) Beziehung(en) beendet ($summary)."
        $status = 'Ready'
    }
    elseif ($problems.Count -eq 0) {
        $message = "Phase 2 abgeschlossen: $summary."
        $status = 'Ready'
    }
    else {
        $message = 'Phase 2 unvollständig: ' + ($problems -join ' ') + " ($summary)"
        $status = 'Failed'
    }

    return New-Phase2Result -Status $status -Message $message -Count $totals
}

# ---------------------------------------------------------------------------
# Ablauf
# ---------------------------------------------------------------------------

function Read-GovernanceConfiguration {
    <#
    .SYNOPSIS
        Liest die governanceRelationships.json des Masters und prüft, dass sie zu diesem Master gehört.
    .DESCRIPTION
        governanceTenantPrimaryDomain muss zu -GoverningTenantFqdn passen (ohne Beachtung der Groß-/Kleinschreibung);
        sonst bricht die Funktion mit einer Ausnahme ab. Das geschieht vor jeder Anmeldung. Die Datei wird nur
        gelesen, nie geschrieben; im Lauf wird nichts in JSON gespeichert.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $ConfigurationPath,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn
    )

    $configuration = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json -ErrorAction Stop
    $configuredMaster = [string] (Get-SafeProperty -InputObject $configuration -Name 'governanceTenantPrimaryDomain')

    if ($configuredMaster -ne $GoverningTenantFqdn) {
        throw "Die Konfiguration gehört zum Master '$configuredMaster', nicht zu '$GoverningTenantFqdn': $ConfigurationPath"
    }

    return $configuration
}

function Get-TenantGroupList {
    <#
    .SYNOPSIS
        Liest die Tenant-Gruppen tenantGroupBank, tenantGroupInhouse und tenantGroupResource aus der Konfiguration.
    .DESCRIPTION
        Je Gruppe aus $script:TenantGroupPrefixes ein Objekt mit Name, Prefix und Entries (TenantPrimaryDomain und
        TenantId; fehlende Werte sind leer). Fehlt eine Gruppe in der Datei, ist ihre Liste leer. Andere Schlüssel
        tenantGroup* zählen für die Zuordnung zu einem Präfix nicht. Aufruf immer mit @(...).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Configuration
    )

    foreach ($groupName in $script:TenantGroupPrefixes.Keys) {
        $entries = @(
            foreach ($entry in @(Get-SafeArray -InputObject $Configuration -Name $groupName)) {
                [pscustomobject]@{
                    TenantPrimaryDomain = ([string] (Get-SafeProperty -InputObject $entry -Name 'tenantPrimaryDomain')).Trim()
                    TenantId            = ([string] (Get-SafeProperty -InputObject $entry -Name 'tenantId')).Trim()
                }
            }
        )

        [pscustomobject]@{
            Name    = [string] $groupName
            Prefix  = [string] $script:TenantGroupPrefixes[$groupName]
            Entries = $entries
        }
    }
}

function Resolve-MemberTenantGroup {
    <#
    .SYNOPSIS
        Ordnet einen Member anhand der Konfiguration genau einer Tenant-Gruppe und damit seinem Template-Präfix zu.
    .DESCRIPTION
        Der Member wird über tenantPrimaryDomain (ohne Beachtung der Groß-/Kleinschreibung) oder, wenn der Eintrag
        eine tenantId trägt, über die Tenant-ID gefunden. Steht er in genau einer Gruppe, liefert die Funktion
        Gruppe und Präfix. Steht er in mehreren Gruppen oder in keiner, liefert sie eine Fehlermeldung ohne Gruppe:
        Die Zuordnung wird nie geraten. Mehrere Einträge derselben Gruppe zählen als eine Gruppe. Kein Graph-Aufruf.
    .PARAMETER TenantGroup
        Die Gruppen aus Get-TenantGroupList.
    .PARAMETER ConfigurationPath
        Optional. Nur für die Fehlermeldung.
    .OUTPUTS
        PSCustomObject mit Group, Prefix und Error (leer, wenn die Zuordnung eindeutig ist).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [string] $MemberTenantId = '',

        [Parameter(Mandatory)]
        [object[]] $TenantGroup,

        [string] $ConfigurationPath = ''
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $memberGuid = [guid]::Empty
    $hasMemberGuid = [guid]::TryParse($MemberTenantId, [ref] $memberGuid)
    $found = [System.Collections.Generic.List[object]]::new()

    foreach ($group in $TenantGroup) {
        foreach ($entry in @($group.Entries)) {
            $entryGuid = [guid]::Empty
            $sameDomain = [bool] $entry.TenantPrimaryDomain -and
                [string]::Equals($entry.TenantPrimaryDomain, $MemberFqdn, $comparison)
            $sameId = $hasMemberGuid -and
                [guid]::TryParse($entry.TenantId, [ref] $entryGuid) -and
                $entryGuid -eq $memberGuid

            if ($sameDomain -or $sameId) {
                $found.Add($group)
                break
            }
        }
    }

    if ($found.Count -eq 1) {
        return [pscustomobject]@{ Group = $found[0].Name; Prefix = $found[0].Prefix; Error = '' }
    }

    $where = if ($ConfigurationPath) { "der Konfiguration '$ConfigurationPath'" } else { 'der Konfiguration' }

    if ($found.Count -eq 0) {
        $known = @($TenantGroup | ForEach-Object { $_.Name }) -join ', '
        $message = (
            "Der Member '$MemberFqdn' steht in keiner Tenant-Gruppe ($known) $where. Die Gruppe wird nicht " +
            'geraten; ohne Gruppe gibt es kein Template-Präfix.'
        )
    }
    else {
        $names = @($found | ForEach-Object { $_.Name }) -join ', '
        $message = (
            "Der Member '$MemberFqdn' steht in mehreren Tenant-Gruppen ($names) $where. Ein Member gehört genau " +
            'einer Gruppe an; die Gruppe wird nicht geraten.'
        )
    }

    return [pscustomobject]@{ Group = ''; Prefix = ''; Error = $message }
}

function Get-GovernedTenantList {
    <#
    .SYNOPSIS
        Bildet die Member-Liste aus -GovernedTenantFqdn und/oder der Konfigurationsdatei.
    .DESCRIPTION
        Nur -GovernedTenantFqdn: genau diese Member. Nur -ConfigurationPath: alle tenantPrimaryDomain-Einträge
        der Gruppen tenantGroup* ohne Doppelte (Vergleich ohne Beachtung der Groß-/Kleinschreibung). Beides: die
        genannten Member, die alle in der Konfiguration stehen müssen, da die Konfiguration festlegt, welche
        Beziehungen bestehen. governanceTenantPrimaryDomain muss zum Master passen. Aufruf immer mit @(...).
    #>
    param(
        [string[]] $GovernedTenantFqdn = @(),

        [string] $ConfigurationPath = '',

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn
    )

    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $requested = [System.Collections.Generic.List[string]]::new()
    $requestedSet = [System.Collections.Generic.HashSet[string]]::new($comparer)
    $configured = [System.Collections.Generic.List[string]]::new()
    $configuredSet = [System.Collections.Generic.HashSet[string]]::new($comparer)

    foreach ($fqdn in @($GovernedTenantFqdn)) {
        if (-not [string]::IsNullOrWhiteSpace($fqdn) -and $requestedSet.Add($fqdn.Trim())) {
            $requested.Add($fqdn.Trim())
        }
    }

    if ($ConfigurationPath) {
        $configuration = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
        $groups = @($configuration.PSObject.Properties | Where-Object { $_.Name -like 'tenantGroup*' })

        foreach ($group in $groups) {
            foreach ($entry in @($group.Value)) {
                $domain = ([string] (Get-SafeProperty -InputObject $entry -Name 'tenantPrimaryDomain')).Trim()

                if ($domain -and $configuredSet.Add($domain)) {
                    $configured.Add($domain)
                }
            }
        }
    }

    if ($ConfigurationPath -and $requested.Count -gt 0) {
        foreach ($fqdn in $requested) {
            if (-not $configuredSet.Contains($fqdn)) {
                throw "Der Member '$fqdn' steht nicht in der Konfiguration: $ConfigurationPath"
            }
        }

        $selected = $requested
    }
    elseif ($ConfigurationPath) {
        $selected = $configured
    }
    else {
        $selected = $requested
    }

    if ($selected.Count -eq 0) {
        throw 'Es ist kein Member angegeben. Verwenden Sie -GovernedTenantFqdn oder eine -ConfigurationPath mit Einträgen.'
    }

    $selected
}

function Assert-MemberLimit {
    <#
    .SYNOPSIS
        Stoppt mit einer klaren Meldung, wenn mehr Member angegeben sind, als ein Lauf bearbeitet.
    .DESCRIPTION
        Alle Tokens des Laufs bleiben bis zum Ende im Arbeitsspeicher der einen Engine (es wird nichts auf die
        Festplatte geschrieben), und ihre Gültigkeit ist begrenzt. Deshalb gilt ein Höchstwert je Lauf.
    #>
    param(
        [string[]] $Member = @(),

        [int] $Maximum = $script:MaximumMembersPerRun
    )

    $count = @($Member).Count

    if ($count -gt $Maximum) {
        throw (
            "Es sind $count Member angegeben; ein Lauf bearbeitet höchstens $Maximum. Alle Tokens des Laufs " +
            'bleiben bis zum Ende im Arbeitsspeicher (es wird nichts auf die Festplatte geschrieben), und ihre ' +
            'Gültigkeit ist begrenzt. Bitte die Member auf mehrere Läufe aufteilen.'
        )
    }
}

function New-MemberResult {
    <#
    .SYNOPSIS
        Erzeugt das Ergebnisobjekt je Member; die Standardansicht zeigt Member, Status, InvitationId und Duration.
    .DESCRIPTION
        Status: Invited (Phase 1: Einladung im Master bestätigt; Phase 2 lief nicht), Ready (Phase 1 bestätigt, bei
        Phase 2 alle Beziehungen hergestellt und geprüft), Failed oder Planned (nur -WhatIf). RoleUsed ist die Rolle,
        mit der der Member bearbeitet wurde (bei einem Konto aus dem Master, das die Rolle über Delegation im Token
        trägt, mit dem Zusatz " (Delegation)"); RoleActivated
        ist $true, wenn das Skript sie aktiviert oder erneuert hat (nicht, wenn sie schon aktiv war und genügend Zeit
        hatte, und nie bei einer Rolle über Delegation). Templates sind die im Master
        ermittelten verwalteten Templates der Tenant-Gruppe des Members (leer, wenn nichts ermittelt wurde);
        TemplateCount ist ihre Anzahl. Created, Renewed, Current, Pending, Orphans, Empty, Terminated, TerminationFailed,
        TerminationSkipped und TerminationDeclined sind die Zählwerte von Phase 2 (0, wenn Phase 2
        nicht lief): neu angelegte und erneuerte Beziehungen (jeweils nach der Prüfung im Master aktiv), aktuelle
        Beziehungen, offene Requests, gemeldete verwaiste und leere Beziehungen, beendete Beziehungen (Terminated),
        fehlgeschlagene Beendigungsversuche (TerminationFailed: PATCH oder Prüfung fehlgeschlagen), wegen einer
        fehlenden Voraussetzung oder des Schutzes vor Selbstaussperrung übersprungene Beziehungen (TerminationSkipped)
        und Beziehungen, deren Beenden der Operator abgelehnt hat (TerminationDeclined; der Member bleibt Ready).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [string] $Mode = '',

        [Parameter(Mandatory)]
        [ValidateSet('Invited', 'Ready', 'Failed', 'Planned')]
        [string] $Status,

        [string] $InvitationId = '',

        [bool] $InvitationReused = $false,

        [string] $RoleUsed = '',

        [bool] $RoleActivated = $false,

        [timespan] $Duration = [timespan]::Zero,

        [string] $Message = '',

        [object[]] $Templates = @(),

        [int] $Created = 0,

        [int] $Renewed = 0,

        [int] $Current = 0,

        [int] $Pending = 0,

        [int] $Orphans = 0,

        [int] $Empty = 0,

        [int] $Terminated = 0,

        [int] $TerminationFailed = 0,

        [int] $TerminationSkipped = 0,

        [int] $TerminationDeclined = 0
    )

    $discovered = @($Templates | Where-Object { $null -ne $_ })

    $result = [pscustomobject]@{
        Member            = $Member
        Status            = $Status
        Mode              = $Mode
        InvitationId      = $InvitationId
        InvitationReused  = $InvitationReused
        RoleUsed          = $RoleUsed
        RoleActivated     = $RoleActivated
        Duration          = $Duration.ToString('hh\:mm\:ss')
        DurationSeconds   = [int] [Math]::Round($Duration.TotalSeconds)
        Message           = $Message
        Templates         = $discovered
        TemplateCount     = $discovered.Count
        Created           = $Created
        Renewed           = $Renewed
        Current           = $Current
        Pending           = $Pending
        Orphans           = $Orphans
        Empty             = $Empty
        Terminated        = $Terminated
        TerminationFailed = $TerminationFailed
        TerminationSkipped = $TerminationSkipped
        TerminationDeclined = $TerminationDeclined
    }

    $displayProperties = [string[]] @('Member', 'Status', 'InvitationId', 'Duration')
    $displaySet = [System.Management.Automation.PSPropertySet]::new('DefaultDisplayPropertySet', $displayProperties)
    $standardMembers = [System.Management.Automation.PSMemberSet]::new(
        'PSStandardMembers',
        [System.Management.Automation.PSMemberInfo[]] @($displaySet)
    )
    $result.PSObject.Members.Add($standardMembers)

    return $result
}

function Get-MemberPreflightError {
    <#
    .SYNOPSIS
        Prüft ohne Aufruf, ob ein Member bearbeitet werden kann: Tenant-ID aufgelöst und nicht der Master.
    .OUTPUTS
        Die Fehlermeldung oder $null.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [string] $MemberTenantId = '',

        [Parameter(Mandatory)]
        [string] $MasterTenantId
    )

    if (-not $MemberTenantId) {
        return (
            "Die Tenant-ID zu '$MemberFqdn' konnte nicht ermittelt werden (FQDN prüfen oder " +
            'login.microsoftonline.com nicht erreichbar).'
        )
    }

    if ([string]::Equals($MemberTenantId, $MasterTenantId, [System.StringComparison]::OrdinalIgnoreCase)) {
        return 'Der Member-Tenant entspricht dem Master-Tenant; ein Tenant kann sich nicht selbst verwalten.'
    }

    return $null
}

function Get-MemberPlan {
    <#
    .SYNOPSIS
        Bereitet einen Member vor (nur lesend): Tenant-ID prüfen und den Modus bestimmen.
    .DESCRIPTION
        Der Modus ist reconciliation, wenn zwischen Master und Member mindestens eine aktive Beziehung (status
        active) besteht, sonst onboarding. Die Existenzprüfung ist unabhängig vom Verwaltungsfilter
        Test-ManagedRelationship: addOnTenant, das Systemtemplate default und andere Status zählen nur für die
        Planung in Phase 2 nicht als verwaltet; eine aktive Beziehung verhindert die Einladung in jedem Fall. Eine
        Beziehung mit einem anderen Status als active (etwa terminationRequestedByGoverningTenant) gilt nicht als
        aktiv; dass dann eine neue Einladung folgt, ist eine Annahme, die live zu prüfen ist. Fehler werden nicht
        ausgelöst, sondern in der Eigenschaft Error zurückgegeben, damit der Stapel mit dem nächsten Member
        weiterläuft. Der Aufruf erfolgt innerhalb der Master-Sitzung.
    .PARAMETER MemberTenantId
        Aufgelöste Tenant-ID des Members; leer, wenn sie nicht ermittelt werden konnte.
    .OUTPUTS
        PSCustomObject mit MemberFqdn, MemberTenantId, Mode, MasterTenantName, ActiveCount, ManagedCount, Error sowie
        Group, Prefix und Templates (leer; Invoke-TemplateDiscovery füllt sie nach der Modusbestimmung) sowie
        KnownTemplates (leer; alle Templates des Masters, ebenfalls von Invoke-TemplateDiscovery), TemplatesLoaded
        ($false; Invoke-TemplateDiscovery setzt es erst, wenn der Master mindestens ein Template geliefert hat: die
        Voraussetzung dafür, verwaiste Beziehungen anzubieten) und NoTemplatesMessage (leer; die Meldung für einen
        Member im Modus reconciliation, dessen Tenant-Gruppe keine Templates hat: Er wird angemeldet, damit die
        Beendigungsphase nach Requests und Prüfung laufen kann; ohne erfolgreich beendete oder übersprungene Kandidaten
        bleibt er mit dieser Meldung Failed).
    #>
    param(
        [Parameter(Mandatory)]
        [string] $MemberFqdn,

        [string] $MemberTenantId = '',

        [Parameter(Mandatory)]
        [string] $MasterTenantId
    )

    $plan = [pscustomobject]@{
        MemberFqdn         = $MemberFqdn
        MemberTenantId     = $null
        Mode               = $null
        MasterTenantName   = $null
        ActiveCount        = 0
        ManagedCount       = 0
        Error              = $null
        Group              = $null
        Prefix             = $null
        Templates          = @()
        KnownTemplates     = @()
        TemplatesLoaded    = $false
        NoTemplatesMessage = ''
    }

    $preflightError = Get-MemberPreflightError -MemberFqdn $MemberFqdn -MemberTenantId $MemberTenantId -MasterTenantId $MasterTenantId

    if ($preflightError) {
        $plan.Error = $preflightError
        return $plan
    }

    $plan.MemberTenantId = $MemberTenantId

    try {
        $relationshipParameters = @{
            GovernedTenantId  = $MemberTenantId
            GoverningTenantId = $MasterTenantId
        }
        $allRelationships = @(Get-GovernanceRelationship @relationshipParameters)
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
        $plan.Error = (
            'Die Beziehungen konnten im Master nicht gelesen werden (Abfrage mit dem Master-Token; der ' +
            "Member-Tenant ist hier nur ein Filterwert, die Anmeldung am Member folgt erst danach): $failure"
        )
        return $plan
    }

    $activeRelationships = @(
        $allRelationships | Where-Object {
            [string] (Get-SafeProperty -InputObject $_ -Name 'status') -eq 'active'
        }
    )
    $plan.ActiveCount = $activeRelationships.Count
    $plan.ManagedCount = @($allRelationships | Where-Object { Test-ManagedRelationship -Relationship $_ }).Count

    if ($activeRelationships.Count -gt 0) {
        $plan.Mode = 'reconciliation'
        $plan.MasterTenantName = [string] (Get-SafeProperty -InputObject $activeRelationships[0] -Name 'governingTenantName')
    }
    else {
        $plan.Mode = 'onboarding'
    }

    return $plan
}

function Write-TemplatePlan {
    <#
    .SYNOPSIS
        Gibt den Template-Plan eines Members aus: eine Tabelle und die Zählung. Es wird nichts gesendet.
    .DESCRIPTION
        Die Logdatei bekommt die Tabelle mit den Spalten Member, Group, Prefix, Template, Version, Tier, Assignments und
        Applications, je verwaltetem Template eine Zeile. Assignments zählt die Einträge von
        delegatedAdministrationRoleAssignments (Rollenzuweisungen), Applications die von
        multiTenantApplicationsToProvision. Die Tabelle wird ohne die Formatierung des Hosts gebaut, damit die Logdatei
        Zeilen ohne Steuerzeichen enthält; auf der Konsole erscheint sie nur mit -Diagnostic. Die Konsole zeigt die kurze
        Fassung: eine Zeile mit Member, Gruppe, Präfix und der Zählung (verwaltet, ignoriert, nicht verwaltet) und je
        verwaltetem Template eine Zeile mit Name, Version und Zahl der Zuweisungen (und Anwendungen). Danach folgt in der
        Logdatei die Zählung: verwaltete Templates, ignorierte Templates anderer Gruppen, nicht verwaltete Namen mit dem
        Präfix und das übersprungene Template default. Ohne verwaltete Templates entfällt die Tabelle; die Zählung bleibt.
    .PARAMETER Template
        Die verwalteten Templates aus Get-ManagedTemplate.
    .PARAMETER Statistic
        Die Zählwerte aus Get-ManagedTemplate.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Member,

        [Parameter(Mandatory)]
        [string] $Group,

        [Parameter(Mandatory)]
        [string] $Prefix,

        [object[]] $Template = @(),

        [Parameter(Mandatory)]
        [hashtable] $Statistic
    )

    $columns = @('Member', 'Group', 'Prefix', 'Template', 'Version', 'Tier', 'Assignments', 'Applications')
    $numeric = @('Version', 'Tier', 'Assignments', 'Applications')
    $rows = @(
        foreach ($item in $Template) {
            [pscustomobject]@{
                Member       = $Member
                Group        = $Group
                Prefix       = $Prefix
                Template     = [string] $item.DisplayName
                Version      = [string] $item.Version
                Tier         = [string] $item.Tier
                Assignments  = [string] $item.RoleCount
                Applications = [string] $item.ApplicationCount
            }
        }
    )

    Write-Log -Detail -Message "Template-Plan für ${Member} (Gruppe $Group, Präfix ${Prefix}); es wird nichts gesendet:"

    if ($rows.Count -gt 0) {
        $width = @{}

        foreach ($column in $columns) {
            $width[$column] = $column.Length

            foreach ($row in $rows) {
                $width[$column] = [Math]::Max($width[$column], ([string] $row.$column).Length)
            }
        }

        $formatRow = {
            param([object] $Row)

            $cells = foreach ($column in $columns) {
                $text = [string] $Row.$column

                if ($numeric -contains $column) { $text.PadLeft($width[$column]) } else { $text.PadRight($width[$column]) }
            }

            ($cells -join ' ').TrimEnd()
        }
        $headerRow = [pscustomobject]@{
            Member       = 'Member'
            Group        = 'Group'
            Prefix       = 'Prefix'
            Template     = 'Template'
            Version      = 'Version'
            Tier         = 'Tier'
            Assignments  = 'Assignments'
            Applications = 'Applications'
        }

        # Die Tabelle steht in der Logdatei; die Konsole zeigt unten die kurze Fassung (auf der Konsole mit -Diagnostic).
        Write-Log -Detail -Message (& $formatRow $headerRow)
        Write-Log -Detail -Message (@($columns | ForEach-Object { '-' * $width[$_] }) -join ' ')

        foreach ($row in $rows) {
            Write-Log -Detail -Message (& $formatRow $row)
        }
    }

    Write-Log -Detail -Message (
        "Templates im Master für Präfix ${Prefix}: verwaltet: $($Statistic.Managed), " +
        "ignoriert (andere Gruppen): $($Statistic.OtherGroup), " +
        "nicht verwaltet (Name mit Präfix): $($Statistic.UnmanagedPrefix), " +
        "default übersprungen: $($Statistic.DefaultSkipped)."
    )

    $dot = $script:ConsoleDot
    $headParts = [System.Collections.Generic.List[string]]::new()
    $headParts.Add("$($Statistic.Managed) verwaltet")

    if ([int] $Statistic.OtherGroup -gt 0) {
        $headParts.Add("$($Statistic.OtherGroup) ignoriert (andere Gruppen)")
    }

    if ([int] $Statistic.UnmanagedPrefix -gt 0) {
        $headParts.Add("$($Statistic.UnmanagedPrefix) nicht verwaltet (Name mit Präfix)")
    }

    Write-Log -Symbol Info -Message "Template-Plan ${Member} $dot Gruppe $Group $dot Präfix ${Prefix} $dot $($headParts -join " $dot ")"

    $nameWidth = 0

    foreach ($row in $rows) {
        $nameWidth = [Math]::Max($nameWidth, ([string] $row.Template).Length)
    }

    foreach ($row in $rows) {
        $assignmentCount = [int] $row.Assignments
        $assignmentNoun = if ($assignmentCount -eq 1) { 'Zuweisung' } else { 'Zuweisungen' }
        $rowText = "$(([string] $row.Template).PadRight($nameWidth))  v$($row.Version)  $assignmentCount $assignmentNoun"
        $applicationCount = [int] $row.Applications

        if ($applicationCount -gt 0) {
            $applicationNoun = if ($applicationCount -eq 1) { 'Anwendung' } else { 'Anwendungen' }
            $rowText += " $dot $applicationCount $applicationNoun"
        }

        Write-Log -Indent 1 -Message $rowText
    }
}

function Invoke-TemplateDiscovery {
    <#
    .SYNOPSIS
        Phase 2, nur lesend: Ermittelt im Master die verwalteten Templates der Tenant-Gruppe jedes Members und gibt
        den Plan aus.
    .DESCRIPTION
        Läuft in der Master-Sitzung, nachdem Master-Phase und Modusbestimmung abgeschlossen sind und bevor sich ein
        Member anmeldet. Der Modus (onboarding oder reconciliation) spielt keine Rolle. Je Member ohne bestehenden
        Fehler:
          1. Gruppe und Präfix stammen aus -Assignment (Resolve-MemberTenantGroup). Ist die Zuordnung nicht
             eindeutig, ist der Member Failed (Error im Plan) und meldet sich nie an.
          2. Die Templates der Gruppe werden je Präfix einmal gelesen (Get-ManagedTemplate) und für alle Member der
             Gruppe verwendet.
          3. Je Member folgen Tabelle und Zählung (Write-TemplatePlan). Hat die Gruppe keine verwalteten Templates,
             ist der Member Failed mit dem Hinweis, zuerst New-GovernancePolicyTemplate.ps1 auszuführen. Eine Ausnahme
             ist ein Member im Modus reconciliation (er hat aktive Beziehungen): Er meldet sich an, wenn ein Beenden
             bestätigt wird (NoTemplatesMessage im Plan; ohne Beenden ist er mit derselben Meldung Failed).
        Die Funktion sendet nichts: Alle Graph-Aufrufe sind GET, auch unter -WhatIf. Ein Lesefehler im Master löst
        eine Ausnahme aus; der Aufrufer beendet dann den Lauf vor dem ersten Member. Die Funktion ändert die Pläne:
        Group, Prefix, Templates, KnownTemplates (alle Templates des Masters mit Id und Anzeigename, auch die anderer
        Gruppen und default; Phase 2 trennt damit verwaiste Beziehungen von Beziehungen zu Templates anderer Gruppen),
        TemplatesLoaded (der Master hat mindestens ein Template geliefert; nur dann werden verwaiste Beziehungen
        angeboten), NoTemplatesMessage und gegebenenfalls Error.
    .PARAMETER Plan
        Die Pläne aus Initialize-MasterPhase (Get-MemberPlan).
    .PARAMETER Assignment
        Je Member-FQDN das Ergebnis von Resolve-MemberTenantGroup (Group, Prefix, Error).
    #>
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Plan,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Assignment
    )

    Assert-SessionKind -Kind Master -Operation 'Invoke-TemplateDiscovery'

    $discoveryByPrefix = @{}

    foreach ($memberPlan in $Plan) {
        if ($null -eq $memberPlan -or $memberPlan.Error) {
            continue
        }

        $memberFqdn = [string] $memberPlan.MemberFqdn

        if (-not $Assignment.Contains($memberFqdn)) {
            throw "Für den Member '$memberFqdn' liegt keine Zuordnung zu einer Tenant-Gruppe vor."
        }

        $resolved = $Assignment[$memberFqdn]

        if ($resolved.Error) {
            $memberPlan.Error = [string] $resolved.Error
            Write-Log -Level WARN -Message "${memberFqdn}: $($memberPlan.Error)"
            continue
        }

        $group = [string] $resolved.Group
        $prefix = [string] $resolved.Prefix

        if (-not $discoveryByPrefix.ContainsKey($prefix)) {
            $statistic = @{}
            $allTemplates = [System.Collections.Generic.List[object]]::new()
            $found = @(Get-ManagedTemplate -Prefix $prefix -Statistic $statistic -AllTemplate $allTemplates)
            $discoveryByPrefix[$prefix] = [pscustomobject]@{
                Template  = $found
                Statistic = $statistic
                All       = $allTemplates.ToArray()
            }
        }

        $discovery = $discoveryByPrefix[$prefix]
        $planParameters = @{
            Member    = $memberFqdn
            Group     = $group
            Prefix    = $prefix
            Template  = $discovery.Template
            Statistic = $discovery.Statistic
        }
        Write-TemplatePlan @planParameters

        $memberPlan.Group = $group
        $memberPlan.Prefix = $prefix
        $memberPlan.KnownTemplates = $discovery.All
        # Verwaiste und leere Beziehungen werden nur angeboten, wenn der Master Templates geliefert hat: Eine leere Liste
        # nach einem Lesefehler darf nie jede Beziehung zu einer verwaisten machen.
        $loaded = ($discovery.All.Count -gt 0)
        Set-PlanValue -Plan $memberPlan -Name 'TemplatesLoaded' -Value $loaded

        if (-not $loaded) {
            Write-Log -Level WARN -Message (
                "${memberFqdn}: Der Master hat kein einziges Template geliefert (auch nicht default). Verwaiste und leere " +
                'Beziehungen werden deshalb nicht zum Beenden angeboten.'
            )
        }

        if ($discovery.Template.Count -eq 0) {
            $noTemplates = (
                "Für die Tenant-Gruppe $group (Präfix $prefix) wurden keine Templates gefunden. " +
                'Zuerst New-GovernancePolicyTemplate.ps1 ausführen.'
            )
            Write-Log -Level WARN -Message "${memberFqdn}: $noTemplates"

            # Ein Member mit aktiven Beziehungen wird trotzdem bearbeitet, damit sich verwaiste Beziehungen beenden lassen;
            # ohne bestätigtes Beenden ist er mit dieser Meldung Failed (Invoke-MemberWorkflow). Ein Member im Modus
            # onboarding hat keine Beziehung, die sich beenden ließe: Er ist wie bisher sofort Failed.
            if ($loaded -and [string] $memberPlan.Mode -eq 'reconciliation') {
                Set-PlanValue -Plan $memberPlan -Name 'NoTemplatesMessage' -Value $noTemplates
            }
            else {
                $memberPlan.Error = $noTemplates
            }

            continue
        }

        $memberPlan.Templates = $discovery.Template
    }
}

function Set-PlanValue {
    <#
    .SYNOPSIS
        Setzt einen Wert im Plan eines Members; fehlt die Eigenschaft (ein selbst gebauter Plan), wird sie angelegt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Plan.PSObject.Properties[$Name]) {
        $Plan | Add-Member -MemberType NoteProperty -Name $Name -Value $Value
    }
    else {
        $Plan.$Name = $Value
    }
}

function Invoke-MemberPhase1 {
    <#
    .SYNOPSIS
        Phase 1 in der offenen Member-Sitzung (Anmeldung, Rolle, Einladung, Bestätigung im Master) und anschließend Phase 2.
    .DESCRIPTION
        Der Aufruf gehört in Use-GovernanceSession mit der Member-Sitzung; sonst stoppt die Funktion, bevor etwas
        angemeldet oder gesendet wird. Ablauf:
          1. Anmeldung am Member (Connect-GovernanceTenant): Tenant, delegiertes Token und Scopes werden geprüft; der
             optionale Scope TenantGovernance-Relationship.ReadWrite.All gehört nicht dazu.
          2. Rolle bereitstellen (Initialize-GovernanceRole): eine aktive Rolle verwenden, per PIM aktivieren oder, wenn
             sie weniger als 15 Minuten läuft und -RenewExpiringRole gesetzt ist, erneuern; falls nötig zweite
             Anmeldung, Zugriff und Restlaufzeit prüfen. Unter -WhatIf wird eine nur berechtigte oder zu erneuernde
             Rolle nicht aktiviert; der Member ist dann Planned. Ein Konto aus dem Master (Delegation, GDAP) hat im
             Member kein Benutzerobjekt: Seine Rolle wird aus dem Claim wids des Tokens übernommen, ohne PIM-Abfrage,
             Aktivierung und zweite Anmeldung (Initialize-DelegatedRole).
          3. Modus reconciliation: keine Einladung; Status Ready.
          4. Modus onboarding: eine gültige vorhandene Einladung an den Master wiederverwenden, sonst im Member
             senden (unter -WhatIf nicht gesendet: Planned). Danach bestätigt der Master die Einladung über Graph
             (verschachtelte Master-Sitzung, Backoff für die Propagation). Ist sie nach -TimeoutSeconds nicht
             sichtbar, schlägt der Member fehl.
          5. Phase 2 (Invoke-MemberPhase2) in derselben Member-Sitzung, ohne zweite Anmeldung: Abgleich, Requests
             anlegen, annehmen und prüfen, zuletzt die Phase BEENDEN. Dort werden die aktiven Beziehungen frisch im
             Master gelesen, Voraussetzungen geprüft und bestätigte Beziehungen beendet. Ohne verwaltete Templates
             (kein -ConfigurationPath) entfällt Phase 2, und das Ergebnis von Phase 1 bleibt.
    .OUTPUTS
        PSCustomObject mit Status, InvitationId, InvitationReused, Message und Phase2 (das Ergebnis von
        Invoke-MemberPhase2 oder $null). Rolle und Dauer ergänzt Invoke-MemberWorkflow.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [object] $MemberSession,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Plan,

        [ValidateRange(1, 1440)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    Assert-ActiveSession -Session $MemberSession

    $memberFqdn = $MemberSession.TenantFqdn
    $masterFqdn = $MasterSession.TenantFqdn
    $mode = [string] $Plan.Mode

    $null = Connect-GovernanceTenant -Session $MemberSession

    $roleParameters = @{
        Session                  = $MemberSession
        Justification            = $RoleActivationJustification
        TicketNumber             = $RoleActivationTicketNumber
        TicketSystem             = $RoleActivationTicketSystem
        RenewExpiringRole        = [bool] $RenewExpiringRole
        ActivationTimeoutSeconds = [Math]::Min(120, $TimeoutSeconds)
    }

    if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
        $roleParameters.DurationMinutes = $RoleActivationDurationMinutes
    }

    $null = Initialize-GovernanceRole @roleParameters

    if ($MemberSession.RoleSkippedByWhatIf) {
        $next = if ($mode -eq 'onboarding') {
            'Danach würde die Einladung geprüft und bei Bedarf gesendet.'
        }
        else {
            'Danach würde die Anmeldung bestätigt.'
        }

        return [pscustomobject]@{
            Status           = 'Planned'
            InvitationId     = ''
            InvitationReused = $false
            Message          = (
                "WhatIf (Modus $mode): Die Rolle '$($MemberSession.RoleName)' $($MemberSession.RolePlan). $next"
            )
        }
    }

    if ($mode -ne 'onboarding') {
        Write-Log -Symbol Done -Message "${memberFqdn}: Anmeldung und Rolle bestätigt; im Modus reconciliation ist keine Einladung nötig."
        $outcome = [pscustomobject]@{
            Status           = 'Ready'
            InvitationId     = ''
            InvitationReused = $false
            Message          = (
                'Anmeldung und Rolle im Member bestätigt (keine Einladung nötig); ohne -ConfigurationPath entfällt ' +
                'Phase 2 (Request und Annahme).'
            )
            Phase2           = $null
        }
    }
    else {
        $listParameters = @{
            GoverningTenantId = $MasterSession.TenantId
            GovernedTenantId  = $MemberSession.TenantId
            ValidOnly         = $true
        }
        $existing = @(Get-GovernanceInvitation @listParameters)
        $reused = $false

        if ($existing.Count -gt 0) {
            $invitation = $existing[0]
            $reused = $true
            Write-Log -Symbol Info -Message "${memberFqdn}: Eine gültige Einladung an den Master besteht bereits und wird wiederverwendet: $($invitation.Id)"
        }
        else {
            if (-not $PSCmdlet.ShouldProcess($memberFqdn, "Governance-Einladung an den Master $masterFqdn senden")) {
                return [pscustomobject]@{
                    Status           = 'Planned'
                    InvitationId     = ''
                    InvitationReused = $false
                    Message          = (
                        'WhatIf (Modus onboarding): Es besteht keine gültige Einladung an den Master; ' +
                        'sie würde gesendet.'
                    )
                }
            }

            Write-Log -Symbol Action -Message "${memberFqdn}: Sende die Governance-Einladung an den Master $masterFqdn."
            $invitation = New-GovernanceInvitation -GoverningTenantId $MasterSession.TenantId
        }

        # Maßgeblich ist, was der Master über Graph zeigt, nicht die Antwort des Members.
        $confirmParameters = @{
            MasterTenantId       = $MasterSession.TenantId
            MemberTenantId       = $MemberSession.TenantId
            ExpectedInvitationId = $invitation.Id
            TimeoutSeconds       = $TimeoutSeconds
        }
        $confirmed = Use-GovernanceSession -Session $MasterSession -ScriptBlock {
            Confirm-GovernanceInvitation @confirmParameters
        }

        if ($null -eq $confirmed) {
            throw (
                "Propagation-Timeout: Die Einladung ist nach $TimeoutSeconds Sekunden im Master nicht sichtbar. " +
                'Es wird kein Request erzeugt.'
            )
        }

        $until = Format-UtcAndLocalTime -Utc $confirmed.ExpirationUtc
        Write-Log -Symbol Done -Message "${memberFqdn}: Einladung $($confirmed.Id) im Master bestätigt (gültig bis $until, wiederverwendet: $reused)."
        $outcome = [pscustomobject]@{
            Status           = 'Invited'
            InvitationId     = $confirmed.Id
            InvitationReused = $reused
            Message          = 'Einladung im Master bestätigt; ohne -ConfigurationPath entfällt Phase 2 (Request und Annahme).'
            Phase2           = $null
        }
    }

    # Phase 2 (Abgleich, Request und Annahme) läuft in derselben offenen Member-Sitzung, ohne zweite Anmeldung des
    # Members. Ohne verwaltete Templates (kein -ConfigurationPath) liefert sie $null, und das Ergebnis von Phase 1 bleibt.
    $phase2Parameters = @{
        MemberSession  = $MemberSession
        MasterSession  = $MasterSession
        Plan           = $Plan
        TimeoutSeconds = $TimeoutSeconds
        RoleActivationJustification = $RoleActivationJustification
        RoleActivationTicketNumber  = $RoleActivationTicketNumber
        RoleActivationTicketSystem  = $RoleActivationTicketSystem
        RenewExpiringRole           = $RenewExpiringRole
    }

    if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
        $phase2Parameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
    }

    $phase2 = Invoke-MemberPhase2 @phase2Parameters

    if ($null -ne $phase2) {
        $outcome.Status = $phase2.Status
        $outcome.Message = $phase2.Message
        $outcome.Phase2 = $phase2
    }

    return $outcome
}

function Invoke-MemberWorkflow {
    <#
    .SYNOPSIS
        Bearbeitet einen Member in einer eigenen Sitzung und liefert immer ein Ergebnisobjekt, auch bei Fehlern.
    .DESCRIPTION
        Prüft vor der Anmeldung die Restlaufzeit des Master-Tokens (mindestens 15 Minuten), legt die Member-Sitzung an
        und führt Invoke-MemberPhase1 innerhalb von Use-GovernanceSession aus. Darin laufen Anmeldung, Rolle, Einladung
        (falls nötig) und Phase 2: Abgleich, Requests, Annahme, Prüfung und zuletzt die Beendigungsphase. Erst dort werden
        die aktiven Beziehungen frisch gelesen, Orphan und Empty erneut klassifiziert, Voraussetzungen geprüft und je
        Beziehung die getippte Bestätigung abgefragt. Hat die Tenant-Gruppe eines Members mit aktiven Beziehungen keine
        Templates, meldet er sich trotzdem an, damit die Phase BEENDEN nach der Prüfung ausgeführt werden kann. Die
        Zählwerte von Phase 2 stehen im Ergebnis. Die Member-Sitzung bleibt offen, bis dieser Member fertig oder
        gescheitert ist. Jeder Fehler, auch ein geöffneter Schutzschalter der Engine, macht nur diesen Member zu Failed;
        die Meldung steht im Ergebnis und im Log, und der Aufrufer macht mit dem nächsten Member weiter.
    .OUTPUTS
        Ergebnisobjekt von New-MemberResult.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Engine,

        [ValidateRange(1, 1440)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $memberFqdn = [string] $Plan.MemberFqdn
    $mode = [string] $Plan.Mode
    $memberSession = $null

    try {
        try {
            $null = Assert-SessionLifetime -Session $MasterSession
        }
        catch {
            throw (
                "$($_.Exception.Message) Dieser Member wurde nicht bearbeitet; die noch offenen Member bitte in " +
                'einem neuen Lauf starten.'
            )
        }

        $sessionParameters = @{
            Kind              = 'Member'
            Engine            = $Engine
            TenantFqdn        = $memberFqdn
            TenantId          = $Plan.MemberTenantId
            RequiredScopes    = $script:MemberRequiredScopes
            OptionalScopes    = $script:MemberOptionalScopes
            ForbiddenTenantId = $MasterSession.TenantId
        }
        $memberSession = New-GovernanceSession @sessionParameters

        $phaseParameters = @{
            MemberSession               = $memberSession
            MasterSession               = $MasterSession
            Plan                        = $Plan
            RoleActivationJustification = $RoleActivationJustification
            RoleActivationTicketNumber  = $RoleActivationTicketNumber
            RoleActivationTicketSystem  = $RoleActivationTicketSystem
            RenewExpiringRole           = [bool] $RenewExpiringRole
            TimeoutSeconds              = $TimeoutSeconds
        }

        if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
            $phaseParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
        }

        $outcome = Use-GovernanceSession -Session $memberSession -ScriptBlock {
            Invoke-MemberPhase1 @phaseParameters
        }

        $resultParameters = @{
            Member           = $memberFqdn
            Mode             = $mode
            Status           = $outcome.Status
            InvitationId     = $outcome.InvitationId
            InvitationReused = $outcome.InvitationReused
            RoleUsed         = Get-RoleUsedText -Session $memberSession
            RoleActivated    = Test-RoleActivatedInRun -Session $memberSession
            Duration         = $stopwatch.Elapsed
            Message          = $outcome.Message
            Templates        = @(Get-SafeArray -InputObject $Plan -Name 'Templates')
        }
        $phase2 = Get-SafeProperty -InputObject $outcome -Name 'Phase2'

        if ($null -ne $phase2) {
            $resultParameters.Created = $phase2.Created
            $resultParameters.Renewed = $phase2.Renewed
            $resultParameters.Current = $phase2.Current
            $resultParameters.Pending = $phase2.Pending
            $resultParameters.Orphans = $phase2.Orphans
            $resultParameters.Empty = $phase2.Empty
            $resultParameters.Terminated = [int] (Get-SafeProperty -InputObject $phase2 -Name 'Terminated' -Default 0)
            $resultParameters.TerminationFailed = [int] (Get-SafeProperty -InputObject $phase2 -Name 'TerminationFailed' -Default 0)
            $resultParameters.TerminationSkipped = [int] (Get-SafeProperty -InputObject $phase2 -Name 'TerminationSkipped' -Default 0)
            $resultParameters.TerminationDeclined = [int] (Get-SafeProperty -InputObject $phase2 -Name 'TerminationDeclined' -Default 0)
        }

        return New-MemberResult @resultParameters
    }
    catch {
        $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MemberForbiddenMessage
        Write-Log -Level WARN -Message "${memberFqdn}: $failure"

        $failedParameters = @{
            Member        = $memberFqdn
            Mode          = $mode
            Status        = 'Failed'
            RoleUsed      = if ($null -ne $memberSession) { Get-RoleUsedText -Session $memberSession } else { '' }
            RoleActivated = Test-RoleActivatedInRun -Session $memberSession
            Duration      = $stopwatch.Elapsed
            Message       = $failure
            Templates     = @(Get-SafeArray -InputObject $Plan -Name 'Templates')
        }

        return New-MemberResult @failedParameters
    }
}

function Initialize-MasterPhase {
    <#
    .SYNOPSIS
        Master-Phase: Anmeldung, Rolle, Modus aller Member (nur lesend) und die Einstellung für Einladungen.
    .DESCRIPTION
        Alles läuft in der Master-Sitzung. Jeder Fehler bricht den Lauf vor dem ersten Member ab; die Funktion löst
        dann eine Ausnahme aus. Ablauf: am Master anmelden (Tenant, delegiertes Token, Scopes), die Rolle
        bereitstellen (Initialize-GovernanceRole), je Member den Modus bestimmen (Get-MemberPlan) und, wenn
        mindestens ein Member im Modus onboarding ist, die Einstellung canReceiveInvitations lesen
        (Assert-InvitationsEnabled). Die lesenden Schritte laufen für alle Member vor der ersten Anmeldung eines
        Members, damit eine fehlende Rolle oder eine deaktivierte Einstellung sofort auffallen. Ist unter -WhatIf
        die Master-Rolle nur berechtigt oder muss sie erneuert werden, wird nichts aktiviert; ohne die Rolle ist der
        Master nicht verlässlich lesbar, und WhatIfSkipped ist gesetzt.
    .PARAMETER Member
        Einträge mit Fqdn und TenantId (leer, wenn die Tenant-ID nicht aufgelöst werden konnte).
    .OUTPUTS
        PSCustomObject mit Session (Master-Sitzung), Plans (je Member ein Ergebnis von Get-MemberPlan) und
        WhatIfSkipped.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [string] $MasterTenantId,

        [Parameter(Mandatory)]
        [object[]] $Member,

        [ValidateRange(1, 1440)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    $sessionParameters = @{
        Kind           = 'Master'
        Engine         = $Engine
        TenantFqdn     = $GoverningTenantFqdn
        TenantId       = $MasterTenantId
        RequiredScopes = $script:MasterRequiredScopes
    }
    $masterSession = New-GovernanceSession @sessionParameters
    $plans = [System.Collections.Generic.List[object]]::new()
    $roleParameters = @{
        Session                  = $masterSession
        Justification            = $RoleActivationJustification
        TicketNumber             = $RoleActivationTicketNumber
        TicketSystem             = $RoleActivationTicketSystem
        RenewExpiringRole        = [bool] $RenewExpiringRole
        ActivationTimeoutSeconds = [Math]::Min(120, $TimeoutSeconds)
    }

    if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
        $roleParameters.DurationMinutes = $RoleActivationDurationMinutes
    }

    $null = Use-GovernanceSession -Session $masterSession -ScriptBlock {
        $null = Connect-GovernanceTenant -Session $masterSession
        $null = Initialize-GovernanceRole @roleParameters

        if ($masterSession.RoleSkippedByWhatIf) {
            return
        }

        foreach ($entry in $Member) {
            $planParameters = @{
                MemberFqdn     = [string] $entry.Fqdn
                MemberTenantId = [string] $entry.TenantId
                MasterTenantId = $masterSession.TenantId
            }
            $plan = Get-MemberPlan @planParameters

            if ($plan.Error) {
                Write-Log -Level WARN -Message "$($entry.Fqdn): $($plan.Error)"
            }
            else {
                Write-Log -Symbol Info -Message "$($entry.Fqdn): Tenant-ID $($plan.MemberTenantId), Modus $($plan.Mode)."
            }

            $plans.Add($plan)
        }

        $onboarding = @($plans | Where-Object { -not $_.Error -and $_.Mode -eq 'onboarding' })

        if ($onboarding.Count -gt 0) {
            Assert-InvitationsEnabled
            Write-Log -Symbol Done -Message 'Einladungen sind im Master aktiviert (canReceiveInvitations = true).'
        }
    }

    return [pscustomobject]@{
        Session       = $masterSession
        Plans         = $plans.ToArray()
        WhatIfSkipped = [bool] $masterSession.RoleSkippedByWhatIf
    }
}

function Invoke-HandshakeBatch {
    <#
    .SYNOPSIS
        Führt Phase 1 und, mit -ConfigurationPath, Phase 2 für alle Member in einem Lauf aus und liefert je Member ein
        Ergebnisobjekt.
    .DESCRIPTION
        Ablauf: höchstens 20 Member und gültige Tenant-Bezeichner prüfen; mit -ConfigurationPath die Konfiguration
        lesen und prüfen, dass sie zum Master gehört (sonst Abbruch vor jeder Auflösung und Anmeldung); die
        Tenant-IDs auflösen (Master zuerst) und die Tenant-Gruppe jedes Members aus der Konfiguration bestimmen; die
        Engine starten (im finally-Block gestoppt und freigegeben); die Master-Phase ausführen
        (Initialize-MasterPhase); mit -ConfigurationPath danach die Templates der Tenant-Gruppen im Master ermitteln
        (Invoke-TemplateDiscovery, nur lesend); danach die Member nacheinander (Invoke-MemberWorkflow). Ein Fehler in
        der Master-Phase bricht den Lauf vor dem ersten Member mit einer Ausnahme ab, ebenso ein Lesefehler bei der
        Template-Ermittlung. Ein Fehler bei einem Member macht nur diesen Member zu Failed; der Stapel läuft weiter.

        Phase 2 (nur mit -ConfigurationPath): Ohne die Konfiguration ist die Tenant-Gruppe der Member nicht
        bestimmbar; Template-Ermittlung, Request und Annahme entfallen dann, und das Log nennt den Grund. Mit der
        Konfiguration ist ein Member ohne eindeutige Gruppe Failed und wird nicht angemeldet. Ein Member mit aktiven
        Beziehungen und ohne verwaltete Templates wird angemeldet, damit BEENDEN nach der Request-Prüfung Kandidaten
        behandeln kann. Nach Phase 1 durchläuft jeder Member in seiner offenen Sitzung den Abgleich, legt Requests für
        fehlende und veraltete Templates an, nimmt sie im Member an und prüft die Beziehungen im Master
        (Invoke-MemberPhase2). Erst danach werden die aktiven Beziehungen erneut gelesen und Orphan und Empty
        klassifiziert; Voraussetzungen werden vor der getippten Einzelbestätigung geprüft. Ohne passende Antwort,
        mit -Confirm:$false, unter -WhatIf und in einer nicht interaktiven Sitzung wird nichts beendet.

        Unter -WhatIf erfolgen nur Anmeldungen und lesende Aufrufe. Eine nur berechtigte Rolle wird nicht
        aktiviert und eine bald ablaufende nicht erneuert (Status Planned), es wird keine Einladung gesendet, und es
        werden keine Requests angelegt oder angenommen: Das Log nennt, was gesendet würde (Status Planned, wenn
        Requests anstehen). Eine vorhandene gültige Einladung wird bestätigt, ein Member ohne anstehende Requests ist
        Ready. Ist die Master-Rolle nur berechtigt oder muss sie erneuert werden, sind Modus, Einladungseinstellung und
        Templates nicht verlässlich lesbar: Alle Member sind dann Planned (ein Member ohne eindeutige Tenant-Gruppe
        Failed), und kein Member wird angemeldet.
    .OUTPUTS
        Je Member ein Ergebnisobjekt von New-MemberResult, in der Reihenfolge der Member.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string[]] $GovernedTenantFqdn,

        [string] $ConfigurationPath = '',

        [ValidateRange(1, 1440)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole,

        [ValidateRange(1, 240)]
        [int] $TimeoutMinutes = 10
    )

    Assert-MemberLimit -Member $GovernedTenantFqdn

    foreach ($identifier in (@($GoverningTenantFqdn) + @($GovernedTenantFqdn))) {
        if (-not (Test-TenantIdentifier -Value $identifier)) {
            throw "Ungültiger Tenant-Bezeichner '$identifier'; erwartet wird ein FQDN oder eine Tenant-GUID."
        }
    }

    $timeoutSeconds = $TimeoutMinutes * 60
    # Die Rollen-IDs für die Delegation stammen immer aus der Master-Sitzung dieses Laufs.
    $script:GovernanceRoleIds = @{}
    # Zustand der Konsolenausgabe je Lauf: Einrückung, Hinweis auf beta und Zähler der Anmeldungen.
    $script:ConsoleIndent = 0
    $script:BetaNoticeShown = $false
    $script:SignInTotals = @{ Master = 0; Member = 0 }
    $script:DeclinedTerminations = @{}
    $script:PhasesRun = [System.Collections.Generic.List[string]]::new()
    Write-Phase -Title 'VORBEREITUNG'
    Write-Log -Symbol Info -Message "Governance-Handshake: Master $GoverningTenantFqdn, $(@($GovernedTenantFqdn).Count) Member."

    # Die Konfiguration wird vor jeder Auflösung und Anmeldung gelesen: Gehört sie nicht zum Master, endet der Lauf hier.
    $tenantGroups = $null

    if ($ConfigurationPath) {
        $configuration = Read-GovernanceConfiguration -ConfigurationPath $ConfigurationPath -GoverningTenantFqdn $GoverningTenantFqdn
        $tenantGroups = @(Get-TenantGroupList -Configuration $configuration)
    }
    else {
        Write-Log -Message (
            'Phase 2 (Template-Ermittlung) entfällt in diesem Lauf: Ohne -ConfigurationPath ist die Zuordnung der ' +
            'Member zu einer Tenant-Gruppe und damit das Template-Präfix nicht bestimmbar. Damit entfallen auch Request ' +
            'und Annahme; es läuft nur Phase 1 (Einladung).'
        )
    }

    $masterTenantId = Resolve-GovernanceTenantId -Tenant $GoverningTenantFqdn

    if (-not $masterTenantId) {
        throw (
            "Die Tenant-ID des Masters '$GoverningTenantFqdn' konnte nicht ermittelt werden " +
            '(FQDN prüfen oder login.microsoftonline.com nicht erreichbar).'
        )
    }

    Write-Log -Symbol Info -Message "Master ${GoverningTenantFqdn}: Tenant-ID $masterTenantId."

    $members = @(
        foreach ($fqdn in $GovernedTenantFqdn) {
            [pscustomobject]@{
                Fqdn     = $fqdn
                TenantId = [string] (Resolve-GovernanceTenantId -Tenant $fqdn)
            }
        }
    )

    # Tenant-Gruppe und Präfix je Member: nur aus der Konfiguration, ohne Aufruf. Einen Fehler setzt später
    # Invoke-TemplateDiscovery als Fehler des Members.
    $assignments = @{}

    if ($null -ne $tenantGroups) {
        foreach ($entry in $members) {
            $assignmentParameters = @{
                MemberFqdn        = $entry.Fqdn
                MemberTenantId    = $entry.TenantId
                TenantGroup       = $tenantGroups
                ConfigurationPath = $ConfigurationPath
            }
            $assignments[$entry.Fqdn] = Resolve-MemberTenantGroup @assignmentParameters
        }
    }

    $roleOptions = @{
        RoleActivationJustification = $RoleActivationJustification
        RoleActivationTicketNumber  = $RoleActivationTicketNumber
        RoleActivationTicketSystem  = $RoleActivationTicketSystem
        RenewExpiringRole           = [bool] $RenewExpiringRole
        TimeoutSeconds              = $timeoutSeconds
    }

    # Ohne Angabe des Operators sendet selfActivate keine Dauer; jede Stufe reicht sie nur weiter, wenn sie gesetzt ist.
    if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
        $roleOptions.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
    }

    $results = [System.Collections.Generic.List[object]]::new()
    $engine = $null

    try {
        $engine = New-GovernanceEngine
        Write-Log -Symbol Done -Message 'AzureApiEngine gestartet (eine Engine für alle Tenants; Tokens nur im Arbeitsspeicher).'

        try {
            $masterParameters = @{
                Engine              = $engine
                GoverningTenantFqdn = $GoverningTenantFqdn
                MasterTenantId      = $masterTenantId
                Member              = $members
            }
            Write-Phase -Title "PHASE 1 $($script:ConsoleDot) MASTER"
            $masterPhase = Initialize-MasterPhase @masterParameters @roleOptions
        }
        catch {
            $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
            Write-Log -Level ERROR -Message "Master ${GoverningTenantFqdn}: $failure"

            throw "Der Lauf wurde vor dem ersten Member abgebrochen. Master '$GoverningTenantFqdn': $failure"
        }

        if ($masterPhase.WhatIfSkipped) {
            Write-Log -Message (
                'WhatIf: Solange die Master-Rolle nicht aktiviert oder erneuert ist, sind Modus und Einladungseinstellung ' +
                'nicht verlässlich lesbar; die Member werden nicht angemeldet.'
            )

            if ($null -ne $tenantGroups) {
                Write-Log -Message (
                    'WhatIf: Aus demselben Grund entfällt die Template-Ermittlung im Master; geprüft wird nur, ob jeder ' +
                    'Member genau einer Tenant-Gruppe der Konfiguration angehört.'
                )
            }

            foreach ($entry in $members) {
                $preflightParameters = @{
                    MemberFqdn     = $entry.Fqdn
                    MemberTenantId = $entry.TenantId
                    MasterTenantId = $masterTenantId
                }
                $preflightError = Get-MemberPreflightError @preflightParameters

                if ($preflightError) {
                    $results.Add((New-MemberResult -Member $entry.Fqdn -Status 'Failed' -Message $preflightError))
                    continue
                }

                if ($assignments.ContainsKey($entry.Fqdn) -and $assignments[$entry.Fqdn].Error) {
                    $groupError = [string] $assignments[$entry.Fqdn].Error
                    $results.Add((New-MemberResult -Member $entry.Fqdn -Status 'Failed' -Message $groupError))
                    continue
                }

                $plannedMessage = (
                    "WhatIf: Die Rolle '$($masterPhase.Session.RoleName)' im Master $($masterPhase.Session.RolePlan). " +
                    'Erst danach sind Modus und Einladungseinstellung verlässlich lesbar; der Member wird deshalb ' +
                    'nicht angemeldet.'
                )
                $results.Add((New-MemberResult -Member $entry.Fqdn -Status 'Planned' -Message $plannedMessage))
            }
        }
        else {
            # Phase 2, nur lesend: Die Templates der Tenant-Gruppen kommen aus dem Master, bevor sich ein Member anmeldet.
            if ($null -ne $tenantGroups) {
                try {
                    $discoveryParameters = @{
                        Plan       = @($masterPhase.Plans)
                        Assignment = $assignments
                    }
                    Write-Phase -Title "PHASE 2 $($script:ConsoleDot) TEMPLATES"
                    $null = Use-GovernanceSession -Session $masterPhase.Session -ScriptBlock {
                        Invoke-TemplateDiscovery @discoveryParameters
                    }
                }
                catch {
                    $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MasterForbiddenMessage
                    Write-Log -Level ERROR -Message "Master ${GoverningTenantFqdn}: Die Template-Ermittlung ist fehlgeschlagen: $failure"

                    throw (
                        "Der Lauf wurde vor dem ersten Member abgebrochen. Master '$GoverningTenantFqdn': Die " +
                        "Templates konnten nicht gelesen werden: $failure"
                    )
                }
            }

            $total = @($masterPhase.Plans).Count
            $index = 0

            foreach ($plan in $masterPhase.Plans) {
                $index++

                if ($plan.Error) {
                    $results.Add((New-MemberResult -Member $plan.MemberFqdn -Mode ([string] $plan.Mode) -Status 'Failed' -Message $plan.Error))
                    continue
                }

                Write-Phase -Title "MEMBER $index von $total $($script:ConsoleDot) $($plan.MemberFqdn) ($($plan.Mode))" -Kind Member
                Write-Log -Detail -Message "Member $index von ${total}: $($plan.MemberFqdn) (Modus $($plan.Mode))."

                try {
                    $workflowParameters = @{
                        Plan          = $plan
                        MasterSession = $masterPhase.Session
                        Engine        = $engine
                    }
                    $results.Add((Invoke-MemberWorkflow @workflowParameters @roleOptions))
                }
                catch {
                    $failure = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $script:MemberForbiddenMessage
                    Write-Log -Level WARN -Message "$($plan.MemberFqdn): $failure"
                    $failedParameters = @{
                        Member    = $plan.MemberFqdn
                        Mode      = [string] $plan.Mode
                        Status    = 'Failed'
                        Message   = $failure
                        Templates = @(Get-SafeArray -InputObject $plan -Name 'Templates')
                    }
                    $results.Add((New-MemberResult @failedParameters))
                }
            }
        }
    }
    finally {
        Stop-GovernanceEngine -Engine $engine
    }

    $summary = @(
        $results | Group-Object -Property Status | ForEach-Object { '{0} {1}' -f $_.Count, $_.Name }
    ) -join ', '

    Write-Phase -Title 'ZUSAMMENFASSUNG'

    if ($null -ne $tenantGroups) {
        # Nur die Schritte, die in diesem Lauf tatsächlich liefen (Banner über Write-Phase), in fester Reihenfolge.
        $phasesText = @($script:SummaryPhaseNames.Values | Where-Object { $script:PhasesRun.Contains($_) }) -join ', '

        if (-not $phasesText) {
            $phasesText = 'keine'
        }

        Write-Log -Symbol Info -Message "Phasen abgeschlossen: $phasesText. Ergebnis: $summary."
    }
    else {
        Write-Log -Symbol Info -Message "Phase 1 abgeschlossen: $summary. Phase 2 (Request und Annahme) entfällt ohne -ConfigurationPath."
    }

    Write-RunSummary -Result @($results)

    if ($WhatIfPreference) {
        Write-Log -Symbol Info -Message (
            'WhatIf: Es wurden nur Anmeldungen und lesende Aufrufe ausgeführt; keine Rolle aktiviert, keine Einladung ' +
            'gesendet, keine Requests angelegt oder angenommen.'
        )
    }

    foreach ($failed in @($results | Where-Object { $_.Status -eq 'Failed' })) {
        Write-Log -Level WARN -Message "Fehlgeschlagen: $($failed.Member): $($failed.Message)"
    }

    return $results.ToArray()
}

# ---------------------------------------------------------------------------
# Hauptlogik
# ---------------------------------------------------------------------------

# Beim Dot-Sourcing (etwa für Tests) werden nur die Funktionen bereitgestellt.
if ($MyInvocation.InvocationName -eq '.') {
    return
}

Initialize-LogFile -RequestedPath $LogPath
$script:DiagnosticOutput = [bool] $Diagnostic

$memberListParameters = @{
    GovernedTenantFqdn  = $GovernedTenantFqdn
    ConfigurationPath   = $ConfigurationPath
    GoverningTenantFqdn = $GoverningTenantFqdn
}
$members = @(Get-GovernedTenantList @memberListParameters)
Assert-MemberLimit -Member $members

Import-GovernanceEngine -Path $EngineModulePath

$batchParameters = @{
    GoverningTenantFqdn         = $GoverningTenantFqdn
    GovernedTenantFqdn          = $members
    ConfigurationPath           = $ConfigurationPath
    RoleActivationJustification = $RoleActivationJustification
    RoleActivationTicketNumber  = $RoleActivationTicketNumber
    RoleActivationTicketSystem  = $RoleActivationTicketSystem
    RenewExpiringRole           = [bool] $RenewExpiringRole
    TimeoutMinutes              = $TimeoutMinutes
}

# Die Aktivierungsdauer hat keinen Standardwert: Nur eine Angabe des Operators geht weiter (selfActivate sendet sie; ohne sie sendet es keine Dauer).
if ($PSBoundParameters.ContainsKey('RoleActivationDurationMinutes')) {
    $batchParameters.RoleActivationDurationMinutes = $RoleActivationDurationMinutes
}

$handshakeResults = @(Invoke-HandshakeBatch @batchParameters)
$handshakeResults

if (@($handshakeResults | Where-Object { $_.Status -eq 'Failed' }).Count -gt 0) {
    exit 1
}

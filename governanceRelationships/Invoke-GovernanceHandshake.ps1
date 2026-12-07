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

    Restlaufzeit einer aktiven Rolle (Master und Member gleich): Das Log nennt die fachliche Begrenzung ("bereits aktiv,
    Restlaufzeit N Minuten"). Die Konsole trennt danach den Rollenstatus, das PIM-Fenster ("Rollenaktivierung:
    HH:mm-HH:mm Uhr") und die eigenständige Tokenlaufzeit ("Aktuelles Token gültig für weitere N Minuten."). Die
    fachliche Restlaufzeit ergibt sich aus dem spätesten Ende (endDateTime) aller aktiven Zuweisungen der Rolle und dem
    früheren Tokenende; eine Zuweisung ohne Ende macht die Rolle unbefristet. Bleiben weniger als 15 Minuten, kann das Skript die Rolle vor dem ersten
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
        hinter anderen Fenstern liegen kann. Beim ersten Kontakt eines neuen Members wird keine Kontovorgabe übergeben;
        nur ein bereits für exakt dieselbe Tenant-ID bestätigtes Konto darf bei erneuter Anmeldung als LoginHint dienen.
      - Annahme: Vor der Rückfrage zeigt ein Rahmen den Snapshot: Template mit Version, je Rollenzuweisung die Rollen und
        die Gruppe (Anzeigename; fehlt er, die ID, sonst "(unbekannt)"), die Anwendungen und eine Zeile, dass die Annahme
        dem Master diese Rollen im Member-Tenant gewährt. Danach folgt die Rückfrage mit der ConfirmImpact-High-Schwelle
        und den eindeutigen Tasten J, A, N, K, S und ?; der Host liefert nur die Eingabe, nicht mehr eine lokalisierte
        Standard-Tastenleiste mit doppeltem A.
      - Laufzeitstatus: Die Konsole trennt Rollenfenster und die Laufzeit des aktuellen Tokens; das Log nennt zusätzlich
        den fachlich begrenzenden Faktor (Rolle oder Token).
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
    sowie Templates (die ermittelten verwalteten Templates mit Id, DisplayName, Version, Tier, Part, RoleCount,
    ApplicationCount sowie den unveränderten Graph-Sammlungen delegatedAdministrationRoleAssignments und
    multiTenantApplicationsToProvision; leer ohne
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
      - Besteht für ein Template schon ein offener Request (PendingRequest), legt das Skript keinen weiteren an. Der
        vorhandene Request wird in Phase 2 wie ein neuer Request angezeigt, einzeln bestätigt, angenommen und anschließend
        im Master verifiziert. Wird er nicht bestätigt, bleibt er gültig offen und der Member erhält Status Pending statt
        Failed; technisch fehlgeschlagene Lese-, PATCH- oder Verifikationsschritte bleiben Failed.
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

# ---------------------------------------------------------------------------
# Gemeinsame Module des Governance Relationship Toolkits laden
# ---------------------------------------------------------------------------

$toolkitDirectory = Join-Path -Path $PSScriptRoot -ChildPath 'GovernanceToolkit'
$toolkitModules = @(
    'Diagnostics.ps1'
    'Console.ps1'
    'Engine.ps1'
    'Authentication.ps1'
    'Pim.ps1'
    'Templates.ps1'
    'Relationships.ps1'
    'Termination.ps1'
)

foreach ($moduleFile in $toolkitModules) {
    . (Join-Path -Path $toolkitDirectory -ChildPath $moduleFile)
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

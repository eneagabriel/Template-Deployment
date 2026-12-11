#Requires -Version 7.6

<#
.SYNOPSIS
    Zentrale Konstanten, Protokollbereinigung, Hilfsfunktionen und Microsoft-Graph-Fehlerauswertung des Governance-Toolkits.

.DESCRIPTION
    Dieses Modul stellt die gemeinsamen Endpunkte, Berechtigungsumfänge, Rollennamen, Zeitgrenzen sowie alle
    zustandslosen Prüf-, Konvertierungs- und Fehlerauswertungsfunktionen für Master001- und Member-Operationen bereit.
    Es wird von allen Skripten des Governance Relationship Toolkits per Dot-Sourcing geladen und führt selbst keine
    Netzwerk- oder Microsoft-Graph-Aufrufe aus.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Microsoft-Graph-Endpunkte, Berechtigungsumfänge und Laufzeitkonstanten
# ---------------------------------------------------------------------------

# Alle regulären Aufrufe verwenden Microsoft Graph v1.0. Einzige fachliche Ausnahme ist das Anlegen eines Governance
# Requests in New-GovernanceRequest: Der beobachtete Request-Körper mit dem Navigationseigenschafts-Schlüssel
# governancePolicyTemplate@odata.bind wird ausschließlich von beta akzeptiert; v1.0 lehnt ihn mit HTTP 400
# ("Invalid bind property name tenantGovernancePolicyTemplate") ab. Deshalb wählt New-GovernanceRequest den Endpunkt
# anhand der Request-Form und nicht mehr pauschal v1.0. Alle übrigen Aufrufe bleiben unverändert auf v1.0.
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

# Request-Formen, die das Toolkit beim Anlegen eines Governance Requests verwendet. Die Form entscheidet über den
# Endpunkt: 'BetaPolicyTemplateBinding' ist die einzige vom Toolkit erzeugte Form und benötigt beta; 'V1PolicyTemplateBinding'
# bleibt für Aufrufer erhalten, die den historischen v1.0-Schlüssel ausdrücklich verlangen.
$script:DefaultGovernanceRequestShape = 'BetaPolicyTemplateBinding'

# Öffentlicher Client (Microsoft Graph Command Line Tools) mit vorab erteilter Administratoreinwilligung je Tenant.
# Eine abweichende Redirect-URI erzwingt bei einer zweiten Anmeldung einen neuen MSAL-Client mit leerem Cache.
$script:GraphDefaultScope = 'https://graph.microsoft.com/.default'
$script:GraphCliClientId = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
$script:LoopbackRedirectUri = 'http://localhost'

# Erforderliche und optionale delegierte Microsoft-Graph-Berechtigungen für Master001 und Member-Tenants.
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
$script:TemplateMasterRequiredScopes = @(
    'TenantGovernance-PolicyTemplate.Read.All'
) + $script:PimRequiredScopes
$script:RelationshipReadMasterRequiredScopes = @(
    'TenantGovernance-Relationship.Read.All'
    'TenantGovernance-PolicyTemplate.Read.All'
) + $script:PimRequiredScopes
$script:ComparisonReadMasterRequiredScopes = @(
    'TenantGovernance-Relationship.Read.All'
    'TenantGovernance-Request.ReadWrite.All'
    'TenantGovernance-PolicyTemplate.Read.All'
) + $script:PimRequiredScopes
$script:MaintenanceUpdateMasterRequiredScopes = @(
    'TenantGovernance-Relationship.Read.All'
    'TenantGovernance-Request.ReadWrite.All'
    'TenantGovernance-PolicyTemplate.Read.All'
) + $script:PimRequiredScopes
$script:MaintenanceRequestAcceptanceRequiredScopes = @(
    'TenantGovernance-Request.ReadWrite.All'
) + $script:PimRequiredScopes
$script:MemberRequiredScopes = @(
    'TenantGovernance-Invitation.ReadWrite.All'
    'TenantGovernance-Request.ReadWrite.All'
) + $script:PimRequiredScopes
$script:TerminationScope = 'TenantGovernance-Relationship.ReadWrite.All'
$script:MemberOptionalScopes = @($script:TerminationScope)

# Sichtbare Option [6] meldet sich im Member nur für die Beziehungsverwaltung an: Pflicht ist ausschließlich der
# Beendigungs-Scope plus die PIM- und Benutzer-Scopes; Einladungs-, Request- und Settings-Scopes werden nicht verlangt.
$script:RelationshipManagementMemberRequiredScopes = @($script:TerminationScope) + $script:PimRequiredScopes

# Zuordnung der Konfigurationsgruppen in governanceRelationships.json zu den Template-Präfixen im Master001.
$script:TenantGroupPrefixes = [ordered]@{
    tenantGroupBank     = 'Bnk'
    tenantGroupInhouse  = 'Atr'
    tenantGroupResource = 'Rss'
}
$script:DefaultTemplateId = 'default'

# Zentrales Namensmuster verwalteter Templates. Die einzige fachliche Quelle für Get-ManagedTemplate,
# Get-GovernanceTemplatePrefixForName und die globale Template-Klassifikation; der freie Textsuffix folgt separat.
$script:ManagedTemplateNamePattern = '^{0}-Tier(?<Tier>[0-9]+)-(?<Part>[0-9]+)$'

# Fachliche Zustände des globalen Template-Inventars. Die Reihenfolge bildet die Priorität bei der Klassifikation ab.
$script:TemplateManagementStates = @(
    'UnknownTemplateData'
    'DefaultTemplate'
    'MalformedManagedTemplate'
    'ManagedTemplate'
    'UntrackedTemplate'
)

# Zustände der operationellen UntrackedTenant-Einstufung. Sie unterscheiden einen belegten Befund (Verified) von einem
# belegten Leerbefund (Empty) und von einer unterdrückten Aussage (Suppressed). Ein unterdrückter Lauf ist nie der Beweis,
# dass keine unkonfigurierten Tenants existieren.
$script:UntrackedTenantClassificationStates = @(
    'Verified'
    'Empty'
    'Suppressed'
)

# Feste Prioritätsreihenfolge der Verzeichnisrollen für reguläre Governance-Schritte und für das Beenden im Member.
$script:PrimaryGovernanceRoleName = 'Tenant Governance Administrator'
$script:FallbackGovernanceRoleName = 'Global Administrator'
$script:GovernanceRoleNames = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
$script:TerminationRoleName = 'Tenant Governance Relationship Administrator'
$script:TerminationRoleNames = @($script:TerminationRoleName, $script:FallbackGovernanceRoleName)
$script:KnownRoleNames = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName, $script:TerminationRoleName)
$script:TerminationCreatedType = 'approvedByAdmin'
$script:DefaultActivationJustification = 'Automatisierter Governance-Handshake (Invoke-GovernanceHandshake.ps1)'

# Atruvia konfiguriert alle vom Toolkit verwendeten berechtigten PIM-Rollen mit exakt zwei Stunden Aktivierungsdauer.
# Sämtliche Aktivierungs- und Erneuerungspfade verwenden ausschließlich diese fachliche Quelle.
$script:GovernanceRoleActivationDurationMinutes = 120

# Sicherheitsgrenzen für Token-Restlaufzeiten, PIM-Mindestalter und Erkennungsmuster für Graph-Fehlermeldungen.
$script:MinimumRemainingMinutes = 15
$script:PimMinimumActivationAgeMinutes = 5
$script:DurationRefusalPattern = '(?i)ExpirationRule|scheduleInfo|\bexpiration\b|\bduration\b|\bDauer\b'
$script:NoUserObjectPattern = '(?i)Current authenticated context is not valid|requires a signed-in user'
$script:Phase2MinimumMinutes = 5

# Anforderungen an das bereitgestellte AzureApiEngine-Modul und Grenzwerte für den Graph-Transport.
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
$script:GovernanceEngineModule = $null
$script:GovernanceEngineModuleDirectory = ''
$script:GovernanceEngineCommands = @{}
$script:MaximumMembersPerRun = 20

$script:GraphMaximumAttempts = 7
$script:GraphMaximumDelaySeconds = 30
$script:GraphRequestTimeoutSeconds = 60

$script:GuidPattern = '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
$script:SafeIdPattern = '^[0-9A-Za-z_-]{1,64}$'
$script:LogFilePath = $null

# Zustandsmengen der sichtbaren Option [5]. Darstellung und Plan-Konsistenzprüfung lesen dieselben Mengen; die
# Konsistenzprüfung gleicht sie vor jeder Mutation mit den im Planer gespeicherten Zählern ab.
$script:MaintenanceActionableStates = @(
    'Missing_NoRequest'
    'Missing_PendingRequest'
    'Stale_NoRequest'
    'Stale_PendingRequest'
    'Accepted_Unverified'
)
$script:MaintenanceNewRequestStates = @('Missing_NoRequest', 'Stale_NoRequest')
$script:MaintenancePendingRequestStates = @('Missing_PendingRequest', 'Stale_PendingRequest')
$script:MaintenanceBlockedStates = @(
    'Blocked'
    'DataUnavailable'
    'ConflictingPendingRequest'
    'DuplicatePendingRequests'
    'DuplicateActiveRelationships'
)
$script:MaintenanceFailedStates = @('RequestCreationFailed', 'AcceptanceFailed', 'VerificationFailed')

# OtherGroup-Beziehungen sind für Option [5] ausgeschlossen: kein Fehler, kein blockiertes Element, keine Mutation.
$script:MaintenanceExcludedStates = @('Excluded')

# Von Option [4] als abgeschlossen anerkannte Request-Endstatus, die Microsoft Graph v1.0 nicht dokumentiert. Sie gelten
# wie accepted, rejected und expired als Historie und niemals als ausstehende Arbeit.
$script:MaintenanceOtherCompletedRequestStatuses = @('canceled', 'cancelled', 'failed')

# Verifikationsfenster für kürzlich angenommene Governance-Requests der sichtbaren Option [5] in Minuten. Microsoft Graph
# liefert weder einen Annahmezeitpunkt noch eine Referenz auf die entstandene Beziehung. Maßgeblich ist deshalb
# requestDateTime als frühestmöglicher Annahmezeitpunkt: Nur ein angenommener Request der Zielversion, der höchstens so
# lange zurückliegt und keiner aktiven oder beendeten Beziehung zugeordnet werden kann, verhindert eine neue
# Request-Erstellung (AcceptedAwaitingVerification). 60 Minuten decken einen vorherigen Lauf mit PIM-Aktivierung,
# Member-Anmeldung, Annahme und dem Standard-Verifikationszeitlimit von 10 Minuten ab, ohne Requests früherer Tage
# oder unabhängiger Läufe als offene Propagation zu behandeln.
$script:MaintenanceAcceptedVerificationWindowMinutes = 60

# Kategorien, Kandidatentypen und Endergebnisse der sichtbaren Option [6]. Planer, Ausführung, Darstellung und
# Konsistenzprüfung lesen dieselben Mengen; jedes Kandidaten-Item erhält genau ein Endergebnis aus CleanupItemOutcomes.
$script:CleanupCategories = @('Candidate', 'Excluded', 'Blocked', 'NotApplicable', 'Failed')
$script:CleanupCandidateTypes = @('Orphan', 'Empty')
$script:CleanupItemOutcomes = @(
    'TerminatedVerified'
    'TerminationAcceptedUnverified'
    'TerminationOutcomeUnknown'
    'TerminationFailed'
    'SkippedByOperator'
    'SkippedStateChanged'
    'Blocked'
    'WhatIf'
    'NotAttempted'
    'ConfirmationRequired'
)

# Ausschlussgründe, die für die Bereinigung fachlich relevant sind und deshalb in der Member-Auswahl von Option [6]
# erscheinen. Missing, Stale und Onboarding gehören zu den Optionen [5] beziehungsweise [1]; default- und
# addOnTenant-Beziehungen bewertet Option [4] nicht als verwaltete Beziehungen, daher erzeugt der Plan für sie keine Items.
$script:CleanupRelevantExcludeReasonCodes = @(
    'OtherGroup'
    'TerminationRequestedByGoverningTenant'
    'NotSelected'
)

# Zielstatus einer verifizierten Beendigung. Nur genau dieser Status gilt als Erfolg; ein fehlender Datensatz, HTTP 404
# oder jeder andere nicht aktive Status wird nie als verifizierte Beendigung gewertet.
$script:CleanupTerminatedState = 'terminated'

# Aktive Governance-Sitzung und zur Laufzeit aus Master001-Abfragen ermittelte Rollen-IDs für GDAP-Delegationen.
$script:ActiveSession = $null
$script:GovernanceRoleIds = @{}

# Fachliche Hinweise bei HTTP 403 im Master001 bzw. im Member-Tenant.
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
$script:RequestAcceptanceForbiddenMessage = (
    'Governance-Request-Annahme verweigert (HTTP 403): Im aktualisierten Member-Token müssen ' +
    'TenantGovernance-Request.ReadWrite.All und die Rolle Tenant Governance Administrator (bestehender Fallback: ' +
    'Global Administrator) vorhanden sein. Tenant Governance Relationship Administrator wird dafür nicht benötigt.'
)

# ---------------------------------------------------------------------------
# Protokollbereinigung und Logdatei-Initialisierung
# ---------------------------------------------------------------------------

function Protect-SensitiveText {
    <#
    .SYNOPSIS
    Entfernt Bearer-Header und JWT-Zugriffstokens zuverlässig aus Meldungs- und Fehlertexten.

    .DESCRIPTION
    Diese Sicherheitsfunktion schützt sämtliche Konsolen-, Protokoll- und Fehlermeldungen vor dem versehentlichen
    Ausgeben von Zugriffstokens. Sie wird von Write-Log sowie von allen Fehlerbehandlungsroutinen in Engine.ps1,
    Authentication.ps1 und Diagnostics.ps1 aufgerufen. Sie arbeitet rein im lokalen Arbeitsspeicher ohne Bezug zu
    Master001 oder einem Member-Tenant, verändert keinen Tenant-Zustand und ruft Microsoft Graph nicht auf. Aus jedem
    übergebenen Wert entsteht eine bereinigte Zeichenfolge, ohne dass Ausnahmen ausgelöst werden.

    .PARAMETER Value
    Der zu bereinigende Text oder ein beliebiges Objekt, dessen Zeichenfolgenform gefiltert werden soll. Darf $null sein.

    .OUTPUTS
    System.String. Die bereinigte Zeichenfolge, in der Bearer-Werte und JWT-Segmente maskiert sind.

    .NOTES
    Pflichtbestandteil vor jeder Ausgabe über Write-Host oder Add-Content, damit niemals Tokenwerte persistiert werden.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    # Bearer-Kopfzeilen und dreiteilige Base64Url-JWTs werden vor jeder Weiterverarbeitung durch Platzhalter ersetzt.
    $text = [string] $Value
    $text = [regex]::Replace($text, '(?i)\bBearer\s+[A-Za-z0-9._~+/=\-]+', 'Bearer <redacted>')
    $text = [regex]::Replace($text, '\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+', '<redacted-jwt>')
    $text = [regex]::Replace($text, '(?im)\b(authorization|proxy-authorization)\s*[:=]\s*[^\r\n,;}]+', '${1}: <redacted>')
    $text = [regex]::Replace(
        $text,
        '(?i)\b(access_token|refresh_token|client_secret|password)\s*[:=]\s*("?)[^,\s;}"]+("?)',
        '${1}: <redacted>'
    )

    return $text
}

function Get-GovernanceConciseErrorMessage {
    <#
    .SYNOPSIS
    Erzeugt aus einem originalen ErrorRecord eine kurze, einzeilige und tokenbereinigte Operator-Fehlermeldung.

    .DESCRIPTION
    Diese Diagnosefunktion wird vor den interaktiven D/R/H- bzw. D/R/Q-Auswahlprompten nach einem Fehler in Master001
    oder einem Member-Tenant aufgerufen. Sie ersetzt den ErrorRecord nicht und verändert keine Exception; sie liest
    ausschließlich Exception.Message bzw. eine vorhandene Graph-Fehlermeldung, entfernt Zeilenumbrüche und maskiert
    Tokens. Sie ruft keine Microsoft-Graph-Ressource auf und verändert keinen Tenant-Zustand.

    .PARAMETER ErrorRecord
    Der unverändert abgefangene PowerShell-ErrorRecord des fehlgeschlagenen Vorgangs.

    .PARAMETER MaximumLength
    Maximale Zeichenlänge der kurzen Meldung; längere Texte werden mit Auslassungspunkten begrenzt.

    .OUTPUTS
    System.String. Die kurze, bereinigte Fehlermeldung für den normalen Konsolenausgabepfad.

    .NOTES
    Das vollständige ErrorRecord bleibt für New-GovernanceDiagnosticRecord erhalten.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord,

        [ValidateRange(80, 2000)]
        [int] $MaximumLength = 400
    )

    # Eine bereits am ursprünglichen ErrorRecord ergänzte Fachmeldung bevorzugen, damit innere Schichten nur
    # diagnostizieren und keine zweite Operatorfehlermeldung schreiben müssen.
    $message = ''
    $exceptionData = $ErrorRecord.Exception.Data

    if ($null -ne $exceptionData -and $exceptionData.Contains('GovernanceFriendlyMessage')) {
        $message = [string] $exceptionData['GovernanceFriendlyMessage']
    }
    elseif ($ErrorRecord.ErrorDetails -and -not [string]::IsNullOrWhiteSpace([string] $ErrorRecord.ErrorDetails.Message)) {
        $errorInfo = Get-GraphErrorInfo -Value $ErrorRecord
        $message = if ([string]::IsNullOrWhiteSpace($errorInfo.Message)) {
            [string] $ErrorRecord.ErrorDetails.Message
        }
        else {
            [string] $errorInfo.Message
        }
    }
    else {
        $message = [string] $ErrorRecord.Exception.Message
    }

    $message = (Protect-SensitiveText -Value $message) -replace '\s+', ' '
    $message = $message.Trim()

    if ([string]::IsNullOrWhiteSpace($message)) {
        $message = 'Keine Fehlermeldung verfügbar.'
    }

    if ($message.Length -gt $MaximumLength) {
        return $message.Substring(0, $MaximumLength - 1) + '…'
    }

    return $message
}

function Add-GovernanceOperationErrorContext {
    <#
    .SYNOPSIS
    Ergänzt einen originalen Graph-ErrorRecord ausschließlich um sicheren Fach- und Tokenmetadaten-Kontext.

    .DESCRIPTION
    Diese Diagnosefunktion wird unmittelbar vor dem erneuten throw eines fehlgeschlagenen Governance Requests
    aufgerufen. Sie verändert den ursprünglichen ErrorRecord nicht und speichert in Exception.Data nur Vorgang,
    Member-Tenant, Ziel-Request, Templatekontext sowie bereits dekodierte sichere Tokenmetadaten. Weder Zugriffstoken
    noch Authorization-Header werden übernommen. Die Funktion ruft Microsoft Graph nicht auf.

    .PARAMETER ErrorRecord
    Der originale ErrorRecord des fehlgeschlagenen Graph-Aufrufs.

    .PARAMETER Operation
    Der fachliche Vorgang, beispielsweise Governance-Request-Annahme.

    .PARAMETER Tenant
    Der sichtbare Member-FQDN, in dessen aktiver Sitzung der Graph-Aufruf lief.

    .PARAMETER MemberTenantId
    Die Tenant-ID des betroffenen Members.

    .PARAMETER GovernanceRequestId
    Die ID des Governance Requests, nicht die Graph-Request-ID.

    .PARAMETER TemplateId
    Optionale Policy-Template-ID des Requests.

    .PARAMETER TemplateVersion
    Optionale Version des Requestsnapshots.

    .PARAMETER TokenMetadata
    Sichere Metadaten aus Get-GovernanceTokenMetadata; ohne Tokeninhalt.

    .OUTPUTS
    Kein Rückgabewert. Ergänzt Exception.Data am originalen ErrorRecord.

    .NOTES
    Alle Zeichenfolgen werden vor dem Speichern mit Protect-SensitiveText bereinigt. Der Aufrufer reicht denselben
    ErrorRecord anschließend unverändert mit throw weiter.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Operation,

        [string] $Tenant = '',

        [string] $MemberTenantId = '',

        [string] $GovernanceRequestId = '',

        [string] $TemplateId = '',

        [AllowNull()]
        [object] $TemplateVersion = $null,

        [AllowNull()]
        [object] $TokenMetadata = $null
    )

    $data = $ErrorRecord.Exception.Data

    if ($null -eq $data) {
        return
    }

    $data['GovernanceOperation'] = Protect-SensitiveText -Value $Operation
    $data['GovernanceTenant'] = Protect-SensitiveText -Value $Tenant
    $data['MemberTenantId'] = Protect-SensitiveText -Value $MemberTenantId
    $data['GovernanceRequestId'] = Protect-SensitiveText -Value $GovernanceRequestId
    $data['GovernanceTemplateId'] = Protect-SensitiveText -Value $TemplateId

    if ($null -ne $TemplateVersion) {
        $data['GovernanceTemplateVersion'] = [string] $TemplateVersion
    }

    if ($null -ne $TokenMetadata) {
        $data['GovernanceTokenMetadata'] = $TokenMetadata
    }
}

function Get-GovernanceDiagnosticCorrelation {
    <#
    .SYNOPSIS
    Liest verfügbare Korrelations- und Request-IDs aus einem ErrorRecord, ohne fehlende Werte zu erfinden.

    .DESCRIPTION
    Diese rein lesende Diagnosefunktion wird beim Aufbau des Detailobjekts nach einem Master001- oder Member-Fehler
    aufgerufen. Sie prüft bekannte Exception.Data-Schlüssel, optionales innerError in Graph-Fehler-JSON sowie bereits
    vorhandene request-id/correlation-id-Texte. Sie nimmt keinen Microsoft-Graph-Aufruf vor und verändert weder
    ErrorRecord noch Tenant-Zustand. Nicht vorhandene IDs bleiben $null.

    .PARAMETER ErrorRecord
    Der original abgefangene ErrorRecord.

    .OUTPUTS
    PSCustomObject mit CorrelationId, ClientRequestId und RequestId; fehlende Werte sind $null.

    .NOTES
    Die Funktion maskiert gelesene Werte zusätzlich über Protect-SensitiveText, behandelt IDs aber nie als Beleg für Tokens.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    $correlationId = $null
    $clientRequestId = $null
    $requestId = $null

    # Strukturierte IDs aus Exception.Data auslesen, soweit Invoke-Graph oder der Engine-Fehler sie dort hinterlegt hat.
    $data = $ErrorRecord.Exception.Data

    if ($null -ne $data) {
        foreach ($key in @(
                'CorrelationId'
                'correlation-id'
                'GraphCorrelationId'
                'ClientRequestId'
                'client-request-id'
                'GraphClientRequestId'
                'RequestId'
                'request-id'
                'GraphRequestId'
            )) {
            if ($data.Contains($key)) {
                $value = [string] $data[$key]

                if (-not [string]::IsNullOrWhiteSpace($value)) {
                    if ($key -in @('RequestId', 'request-id', 'GraphRequestId')) {
                        $requestId = $value
                    }
                    elseif ($key -in @('ClientRequestId', 'client-request-id', 'GraphClientRequestId')) {
                        $clientRequestId = $value
                    }
                    elseif ($null -eq $correlationId) {
                        $correlationId = $value
                    }
                }
            }
        }
    }

    # Falls vorhanden, innerError der Graph-Antwort aus ErrorDetails parsen.
    $detailText = [string] $ErrorRecord.ErrorDetails

    if ($ErrorRecord.ErrorDetails -and -not [string]::IsNullOrWhiteSpace([string] $ErrorRecord.ErrorDetails.Message)) {
        $detailText += ' ' + [string] $ErrorRecord.ErrorDetails.Message
    }

    try {
        $detailObject = $ErrorRecord.ErrorDetails.Message | ConvertFrom-Json -ErrorAction Stop
        $errorObject = Get-SafeProperty -InputObject $detailObject -Name 'error'
        $innerError = Get-SafeProperty -InputObject $errorObject -Name 'innerError'

        if ($null -eq $clientRequestId) {
            $candidate = [string] (
                Get-SafeProperty -InputObject $innerError -Name 'client-request-id'
            )
            if (-not [string]::IsNullOrWhiteSpace($candidate)) {
                $clientRequestId = $candidate
            }
        }

        if ($null -eq $correlationId) {
            $candidate = [string] (
                Get-SafeProperty -InputObject $innerError -Name 'correlation-id'
            )
            if (-not [string]::IsNullOrWhiteSpace($candidate)) {
                $correlationId = $candidate
            }
        }

        if ($null -eq $requestId) {
            $candidate = [string] (Get-SafeProperty -InputObject $innerError -Name 'request-id')
            if (-not [string]::IsNullOrWhiteSpace($candidate)) {
                $requestId = $candidate
            }
        }
    }
    catch {
        # Unstrukturierten Fehlertext unterhalb nur nach bereits vorhandenen ID-Markierungen durchsuchen.
    }

    $searchText = Protect-SensitiveText -Value (
        (Get-GraphErrorText -ErrorRecord $ErrorRecord) + ' ' + $detailText
    )
    $requestMatch = [regex]::Match($searchText, '(?i)(?<!client-)request-id\s*[:=]\s*([^\s,;)\]]+)')
    $clientRequestMatch = [regex]::Match($searchText, '(?i)client-request-id\s*[:=]\s*([^\s,;)\]]+)')
    $correlationMatch = [regex]::Match($searchText, '(?i)correlation-id\s*[:=]\s*([^\s,;)\]]+)')

    if ($null -eq $requestId -and $requestMatch.Success) {
        $requestId = $requestMatch.Groups[1].Value.TrimEnd('.')
    }

    if ($null -eq $correlationId -and $correlationMatch.Success) {
        $correlationId = $correlationMatch.Groups[1].Value.TrimEnd('.')
    }

    if ($null -eq $clientRequestId -and $clientRequestMatch.Success) {
        $clientRequestId = $clientRequestMatch.Groups[1].Value.TrimEnd('.')
    }

    # Die bisherige Diagnose stellte ClientRequestId als Korrelationsersatz bereit. Diese Abwärtskompatibilität bleibt
    # erhalten, während ClientRequestId nun zusätzlich in einem eigenständigen Feld verfügbar ist.
    if ($null -eq $correlationId -and $null -ne $clientRequestId) {
        $correlationId = $clientRequestId
    }

    return [pscustomobject]@{
        CorrelationId   = if ($null -eq $correlationId) { $null } else { Protect-SensitiveText -Value $correlationId }
        ClientRequestId = if ($null -eq $clientRequestId) { $null } else { Protect-SensitiveText -Value $clientRequestId }
        RequestId       = if ($null -eq $requestId) { $null } else { Protect-SensitiveText -Value $requestId }
    }
}

function New-GovernanceDiagnosticRecord {
    <#
    .SYNOPSIS
    Bewahrt den originalen ErrorRecord und ergänzt ihn um den fachlichen Kontext für die interaktive Detailansicht.

    .DESCRIPTION
    Diese Diagnosefunktion wird unmittelbar im Catch-Block eines fehlgeschlagenen Master001- oder Member-Vorgangs
    aufgerufen. Sie speichert den unveränderten ErrorRecord samt Zeitpunkt, Vorgang, Geschäftsschritt und Tenant-Kontext
    in einem Objekt, das später in Console.ps1 angezeigt oder zur Wiederholung genutzt wird. Zusätzlich ermittelt sie
    vorhandene Request-/Korrelations-IDs, Fehlerstelle und ScriptStackTrace, ohne fehlende Werte zu erfinden. Sie ruft
    keine Microsoft-Graph-Ressource auf und verändert keinen Tenant-Zustand.

    .PARAMETER ErrorRecord
    Der original abgefangene ErrorRecord; er wird als Objekt unverändert erhalten.

    .PARAMETER Operation
    Der kurze technische Vorgangsname, beispielsweise "PIM-Rollen prüfen".

    .PARAMETER BusinessStep
    Der verständliche Governance-Geschäftsschritt, beispielsweise "Erforderliche Master-Rolle sicherstellen".

    .PARAMETER Tenant
    Der betroffene Master001- oder Member-Tenant; darf leer sein, wenn noch kein Tenant-Kontext feststeht.

    .OUTPUTS
    PSCustomObject mit ErrorRecord, Exception, ConciseMessage, Vorgangs-/Tenant-Kontext, HTTP- und Graph-Fehlerdaten,
    Governance-Request-, Template- und sicheren Tokenmetadaten, Fehlerstelle, ScriptStackTrace, Korrelations-ID,
    Client-Request-ID, Request-ID und ExceptionText.

    .NOTES
    Tokens und andere Geheimnisse bleiben im originalen ErrorRecord erhalten, werden aber vor jeder Detailausgabe durch
    Protect-SensitiveText maskiert.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Operation,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $BusinessStep,

        [string] $Tenant = ''
    )

    # Originale Fehlerobjekte und tatsächlich verfügbare Kontextdaten ohne Umwandlung festhalten.
    $correlation = Get-GovernanceDiagnosticCorrelation -ErrorRecord $ErrorRecord
    $position = ''

    if ($null -ne $ErrorRecord.InvocationInfo) {
        if (-not [string]::IsNullOrWhiteSpace([string] $ErrorRecord.InvocationInfo.PositionMessage)) {
            $position = ([string] $ErrorRecord.InvocationInfo.PositionMessage).Trim()
        }
        elseif ($ErrorRecord.InvocationInfo.ScriptName -and $ErrorRecord.InvocationInfo.ScriptLineNumber) {
            $position = '{0}:{1}' -f $ErrorRecord.InvocationInfo.ScriptName, $ErrorRecord.InvocationInfo.ScriptLineNumber
        }
    }

    $diagnosticStackTrace = if ($ErrorRecord.PSObject.Properties['ScriptStackTrace']) {
        [string] $ErrorRecord.PSObject.Properties['ScriptStackTrace'].Value
    }
    else {
        ''
    }
    $exceptionText = Protect-SensitiveText -Value ([string] $ErrorRecord.Exception.ToString())
    $graphError = Get-GraphErrorInfo -Value $ErrorRecord -FallbackMessage ([string] $ErrorRecord.Exception.Message)
    $data = $ErrorRecord.Exception.Data
    $operationRequestId = if ($null -ne $data -and $data.Contains('GovernanceRequestId')) { [string] $data['GovernanceRequestId'] } else { '' }
    $memberTenantId = if ($null -ne $data -and $data.Contains('MemberTenantId')) { [string] $data['MemberTenantId'] } else { '' }
    $templateId = if ($null -ne $data -and $data.Contains('GovernanceTemplateId')) { [string] $data['GovernanceTemplateId'] } else { '' }
    $templateVersion = if ($null -ne $data -and $data.Contains('GovernanceTemplateVersion')) { [string] $data['GovernanceTemplateVersion'] } else { '' }
    $tokenMetadata = if ($null -ne $data -and $data.Contains('GovernanceTokenMetadata')) { $data['GovernanceTokenMetadata'] } else { $null }
    $v1HttpStatusCode = if ($null -ne $data -and $data.Contains('GovernanceV1HttpStatusCode')) {
        [int] $data['GovernanceV1HttpStatusCode']
    }
    else {
        0
    }
    $v1GraphErrorCode = if ($null -ne $data -and $data.Contains('GovernanceV1GraphErrorCode')) {
        Protect-SensitiveText -Value ([string] $data['GovernanceV1GraphErrorCode'])
    }
    else {
        ''
    }
    $v1GraphMessage = if ($null -ne $data -and $data.Contains('GovernanceV1GraphMessage')) {
        Protect-SensitiveText -Value ([string] $data['GovernanceV1GraphMessage'])
    }
    else {
        ''
    }
    $v1RequestId = if ($null -ne $data -and $data.Contains('GovernanceV1RequestId')) {
        Protect-SensitiveText -Value ([string] $data['GovernanceV1RequestId'])
    }
    else {
        ''
    }
    $v1ClientRequestId = if ($null -ne $data -and $data.Contains('GovernanceV1ClientRequestId')) {
        Protect-SensitiveText -Value ([string] $data['GovernanceV1ClientRequestId'])
    }
    else {
        ''
    }

    return [pscustomobject]@{
        ErrorRecord   = $ErrorRecord
        Exception     = $ErrorRecord.Exception
        ConciseMessage = Get-GovernanceConciseErrorMessage -ErrorRecord $ErrorRecord
        Operation     = $Operation
        BusinessStep  = $BusinessStep
        Tenant        = $Tenant
        Timestamp     = [DateTime]::Now
        ErrorType     = [string] $ErrorRecord.Exception.GetType().FullName
        ErrorPosition = $position
        ScriptStackTrace = $diagnosticStackTrace
        CorrelationId = $correlation.CorrelationId
        ClientRequestId = $correlation.ClientRequestId
        RequestId     = $correlation.RequestId
        HttpStatusCode = Get-GraphStatusCode -ErrorRecord $ErrorRecord
        GraphErrorCode = Protect-SensitiveText -Value ([string] $graphError.Code)
        GraphMessage   = Protect-SensitiveText -Value ([string] $graphError.Message)
        GovernanceRequestId = $operationRequestId
        MemberTenantId = $memberTenantId
        TemplateId     = $templateId
        TemplateVersion = $templateVersion
        V1HttpStatusCode = $v1HttpStatusCode
        V1GraphErrorCode = $v1GraphErrorCode
        V1GraphMessage = $v1GraphMessage
        V1RequestId = $v1RequestId
        V1ClientRequestId = $v1ClientRequestId
        TokenMetadata  = $tokenMetadata
        ExceptionText = $exceptionText
    }
}

function Register-GovernanceOperationError {
    <#
    .SYNOPSIS
    Merkt den originalen ErrorRecord eines fehlgeschlagenen Tenant-Vorgangs in der laufenden Toolkit-Sitzung vor.

    .DESCRIPTION
    Diese rein lokale Brückenfunktion wird in bestehenden Catch-Pfaden und Get-GraphFailureMessage aufgerufen, bevor
    der Fehler wie bisher in ein Failed-Ergebnis oder eine kurze Meldung umgewandelt wird. Sie hält ausschließlich den
    originalen ErrorRecord je Tenant in SessionContext.OperationErrorRecords bereit, damit die interaktive
    Diagnosedetails-Ansicht auch bei unverändertem Ergebnisobjekt-Schema auf die Originalexception zugreifen kann.
    Sie verändert keinen Tenant-Zustand und ruft Microsoft Graph nicht auf.

    .PARAMETER ErrorRecord
    Der original abgefangene ErrorRecord.

    .PARAMETER Tenant
    Optionaler betroffener Master001- oder Member-FQDN. Fehlt er, wird die aktuell aktive Governance-Sitzung verwendet.

    .OUTPUTS
    Kein Rückgabewert. Aktualisiert bei vorhandenem Toolkit-Kontext das Diagnosewörterbuch des Kontexts.

    .NOTES
    Speichert keine Tokens oder Autorisierungsheader; die Anzeige maskiert später alle sensiblen Werte.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord,

        [string] $Tenant = ''
    )

    $contextVariable = Get-Variable -Name GovernanceToolkitSessionContext -Scope Global -ErrorAction SilentlyContinue

    if ($null -eq $contextVariable -or $null -eq $contextVariable.Value) {
        return
    }

    $context = $contextVariable.Value
    $tenantKey = $Tenant

    if ([string]::IsNullOrWhiteSpace($tenantKey) -and $null -ne $script:ActiveSession) {
        $tenantKey = [string] $script:ActiveSession.TenantFqdn
    }

    if ([string]::IsNullOrWhiteSpace($tenantKey)) {
        $tenantKey = 'Unknown'
    }

    $errorStore = Get-SafeProperty -InputObject $context -Name 'OperationErrorRecords'

    if ($null -eq $errorStore -or $errorStore -isnot [System.Collections.IDictionary]) {
        $errorStore = @{}
        Set-PlanValue -Plan $context -Name 'OperationErrorRecords' -Value $errorStore
    }

    $errorStore[$tenantKey] = $ErrorRecord
}

function Get-GovernanceOperationError {
    <#
    .SYNOPSIS
    Liefert den zuletzt gespeicherten originalen ErrorRecord eines bestimmten Tenants aus der Toolkit-Sitzung.

    .DESCRIPTION
    Diese rein lokale Nachschlagefunktion wird im Menü- oder Member-Fehlerpfad verwendet, wenn ein bestehendes
    Failed-Ergebnisobjekt den Tenant nennt, aber bewusst keinen ErrorRecord als neue öffentliche Eigenschaft enthält.
    Sie ruft Microsoft Graph nicht auf und verändert keinen Zustand.

    .PARAMETER Tenant
    Der Master001- oder Member-FQDN, für den ein originaler ErrorRecord gesucht wird.

    .OUTPUTS
    System.Management.Automation.ErrorRecord oder $null, falls kein Originalfehler registriert wurde.

    .NOTES
    Erhält das bestehende öffentliche Ergebnisobjekt-Schema unverändert.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Tenant
    )

    $context = Get-Variable -Name GovernanceToolkitSessionContext -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    $errorStore = Get-SafeProperty -InputObject $context -Name 'OperationErrorRecords'

    if ($null -eq $errorStore -or $errorStore -isnot [System.Collections.IDictionary]) {
        return $null
    }

    $matchingKey = @($errorStore.Keys | Where-Object {
            [string]::Equals([string] $_, $Tenant, [System.StringComparison]::OrdinalIgnoreCase)
        }) | Select-Object -First 1

    if ($null -eq $matchingKey) {
        return $null
    }

    return $errorStore[$matchingKey]
}

function Clear-GovernanceOperationError {
    <#
    .SYNOPSIS
    Entfernt vor einem neuen Vorgang den gespeicherten ErrorRecord eines bestimmten Tenants.

    .DESCRIPTION
    Diese rein lokale Hilfsfunktion verhindert, dass ein älterer Diagnosefehler aus einem vorherigen Menüschritt einem
    neuen Failed-Ergebnis des gleichen Masters oder Members zugeordnet wird. Sie arbeitet ausschließlich auf dem
    Diagnosewörterbuch der aktiven Toolkit-Sitzung, ruft Microsoft Graph nicht auf und verändert keinen Tenant-Zustand.

    .PARAMETER Tenant
    Der Master001- oder Member-FQDN, dessen letzter Fehler vor einem erneuten Vorgang entfernt werden soll.

    .OUTPUTS
    Kein Rückgabewert. Entfernt höchstens den passenden Eintrag aus OperationErrorRecords.

    .NOTES
    Das originale Ergebnisobjekt-Schema bleibt vollständig unverändert.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $Tenant
    )

    $context = Get-Variable -Name GovernanceToolkitSessionContext -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    $errorStore = Get-SafeProperty -InputObject $context -Name 'OperationErrorRecords'

    if ($null -eq $errorStore -or $errorStore -isnot [System.Collections.IDictionary]) {
        return
    }

    $matchingKeys = @($errorStore.Keys | Where-Object {
            [string]::Equals([string] $_, $Tenant, [System.StringComparison]::OrdinalIgnoreCase)
        })

    foreach ($matchingKey in $matchingKeys) {
        [void] $errorStore.Remove($matchingKey)
    }
}

function Initialize-LogFile {
    <#
    .SYNOPSIS
    Prüft den gewünschten Pfad der Protokolldatei und aktiviert das Klartext-Dateiprotokoll für den aktuellen Lauf.

    .DESCRIPTION
    Diese Initialisierungsfunktion richtet zu Beginn jedes Operator-Skripts (etwa Invoke-GovernanceRelationship.ps1,
    Get-GovernanceTemplate.ps1 oder Remove-GovernanceRelationshipCandidate.ps1) das optionale Dateiprotokoll ein. Sie arbeitet
    rein lokal ohne Tenant-Kontext (weder Master001 noch Member), verändert keinen Tenant-Zustand und ruft Microsoft
    Graph nicht auf. Sie prüft, ob das Zielverzeichnis existiert, und speichert den aufgelösten Pfad in
    $script:LogFilePath. Existiert das übergeordnete Verzeichnis nicht, bricht sie mit einem sprechenden Fehler ab.

    .PARAMETER RequestedPath
    Optionaler Dateipfad für das UTF-8-Protokoll. Bleibt der Wert leer, erfolgt ausschließlich die Konsolenausgabe.

    .OUTPUTS
    Kein Rückgabewert. Setzt bei gültigem Pfad die Skriptvariable $script:LogFilePath.

    .NOTES
    Legt fehlende Verzeichnisse bewusst nicht automatisch an, um Tippfehler in Pfadangaben sofort sichtbar zu machen.
    #>
    param(
        [string] $RequestedPath
    )

    # Ohne Pfadangabe bleibt die Dateiprotokollierung deaktiviert; ein früherer Pfad derselben Sitzung wird geleert.
    if ([string]::IsNullOrWhiteSpace($RequestedPath)) {
        $script:LogFilePath = $null
        return
    }

    # Relativen Pfad gegen das aktuelle Arbeitsverzeichnis auflösen und das Zielverzeichnis vor dem Lauf prüfen.
    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
        $RequestedPath
    )

    $directory = [System.IO.Path]::GetDirectoryName($fullPath)

    if (-not [System.IO.Directory]::Exists($directory)) {
        throw "Das Verzeichnis für die Logdatei existiert nicht: $directory"
    }

    $script:LogFilePath = $fullPath
}

function Reset-GovernanceRunState {
    <#
    .SYNOPSIS
    Setzt die laufbezogenen Zwischenspeicher für Rollen-IDs, Authentifizierungskontexte, Konsoleneinrückung,
    Anmeldezähler und Phasen zurück.

    .DESCRIPTION
    Diese Hilfsfunktion stellt zu Beginn jedes eigenständigen Laufs (sowohl in Invoke-HandshakeBatch als auch in den
    fokussierten Operator-Skripten) einen sauberen Ausgangszustand her. Sie wird vor der Anmeldung an Master001
    aufgerufen, arbeitet rein lokal im Arbeitsspeicher ohne Microsoft-Graph-Aufruf und verändert keinen Tenant-Zustand.
    Dadurch stammen alle gemerkten Rollen-IDs für GDAP-Delegationen garantiert aus der aktuellen Master001-Sitzung.
    Der persistente Member-Accountkontext eines aktiven Toolkits liegt dagegen separat im globalen Startup-Kontext und
    bleibt je Tenant-ID isoliert über Menüschritte erhalten. Dasselbe gilt für den Tenant-ID-Zwischenspeicher der
    Toolkit-Sitzung; geleert werden nur der Direktlauf-Zwischenspeicher und die gemerkten Auflösungsfehler.

    .OUTPUTS
    Kein Rückgabewert. Initialisiert die laufbezogenen Skriptvariablen neu.

    .NOTES
    Verhindert, dass Zähler oder Rollen-IDs aus einem vorherigen Menüschritt derselben PowerShell-Sitzung nachwirken.
    #>
    param()

    # Skriptlokale Rollen-, Authentifizierungs-, Konsolen- und Phasen-Hilfszustände für einen frischen Lauf leeren.
    $script:GovernanceRoleIds = @{}
    $script:GovernanceAuthenticationContexts = @{}
    $script:ConsoleIndent = 0
    $script:ConsoleLastLineKind = 'Text'
    $script:BetaNoticeShown = $false
    $script:SignInTotals = @{ Master = 0; Member = 0 }
    $script:GovernanceAuthenticationContexts = @{}
    $script:DeclinedTerminations = @{}
    $script:PhasesRun = [System.Collections.Generic.List[string]]::new()

    # Tenant-ID-Zwischenspeicher des Direktlaufs und gemerkte Fehlschläge gelten nur für den einzelnen Fachlauf.
    # Der Zwischenspeicher einer gestarteten Toolkit-Sitzung hängt am Sitzungskontext und bleibt hier unberührt.
    $script:GovernanceTenantIdResolutionCache = [System.Collections.Generic.Dictionary[string, object]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
    $script:GovernanceTenantIdFailureCache = [System.Collections.Generic.Dictionary[string, bool]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
}

# ---------------------------------------------------------------------------
# Sichere Eigenschafts-, Listen-, Datums- und Bezeichnerfunktionen
# ---------------------------------------------------------------------------

function Get-SafeProperty {
    <#
    .SYNOPSIS
    Liest den Wert einer Eigenschaft sicher aus einem PSObject oder Dictionary unter aktivem StrictMode.

    .DESCRIPTION
    Diese Hilfsfunktion schützt alle Lesezugriffe auf Microsoft-Graph-Antworten, Konfigurationsdaten und Sitzungsobjekte
    vor Fehlern durch fehlende optionale Felder unter Set-StrictMode -Version Latest. Sie wird im gesamten Toolkit für
    Antworten aus Master001 und Member-Tenants genutzt, arbeitet rein im Arbeitsspeicher, verändert keinen Zustand und
    ruft Microsoft Graph nicht auf. Fehlt das Objekt oder die benannte Eigenschaft, liefert sie den angegebenen
    Standardwert zurück, ohne eine Ausnahme auszulösen.

    .PARAMETER InputObject
    Das zu lesende PSObject, Hashtable- oder IDictionary-Objekt. Darf $null sein.

    .PARAMETER Name
    Der exakte Name des Schlüssels oder der Eigenschaft, deren Wert benötigt wird.

    .PARAMETER Default
    Der Ersatzwert, falls InputObject $null ist oder die Eigenschaft nicht existiert (Standard: $null).

    .OUTPUTS
    System.Object. Der gefundene Eigenschaftswert oder der angegebene Standardwert.

    .NOTES
    PowerShell rollt Sammlungen in der Pipeline auf; für Mengen wie HashSet oder Listen mit Methodenaufrufen direkt auf
    PSObject.Properties zugreifen und für Aufzählungen Get-SafeArray verwenden.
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

    # Dictionaries (etwa Hashtables aus Tests oder JSON-Strukturen) über Contains prüfen.
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) {
            return $InputObject[$Name]
        }

        return $Default
    }

    # PSObjects über die Metadatensammlung prüfen, damit StrictMode bei fehlenden Feldern nicht abbricht.
    $property = $InputObject.PSObject.Properties[$Name]

    if ($null -eq $property) {
        return $Default
    }

    return $property.Value
}

function Get-SafeArray {
    <#
    .SYNOPSIS
    Liefert die nicht-leeren Elemente einer Listen-Eigenschaft sicher für Aufzählungen zurück.

    .DESCRIPTION
    Diese Hilfsfunktion entnimmt Array- oder Listenfelder (beispielsweise value aus Graph-Seiten, wids aus Token-Claims
    oder delegatedAdministrationRoleAssignments aus Policy-Snapshots) ohne StrictMode-Fehler und filtert $null-Werte
    aus. Sie wird in allen Modulen für Daten aus Master001 und Member-Tenants aufgerufen, arbeitet rein im Speicher
    ohne Microsoft-Graph-Aufruf und verändert keine Daten. Fehlt die Eigenschaft, gibt sie nichts aus.

    .PARAMETER InputObject
    Das Quellobjekt, aus dem die Listen-Eigenschaft gelesen werden soll. Darf $null sein.

    .PARAMETER Name
    Der Name der Listen-Eigenschaft auf dem Quellobjekt.

    .OUTPUTS
    System.Object. Die einzelnen Elemente der Eigenschaft über die Pipeline; Aufrufer fassen das Ergebnis in @(...) ein.

    .NOTES
    Durch @(...) beim Aufrufer entsteht auch bei null oder genau einem Element zuverlässig ein echtes Array.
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

    # Einzelwerte und Listen einheitlich durchlaufen und leere Referenzen ausfiltern.
    foreach ($item in @($value)) {
        if ($null -ne $item) {
            $item
        }
    }
}

function ConvertTo-UtcDateTime {
    <#
    .SYNOPSIS
    Wandelt Zeitangaben aus Microsoft-Graph-Objekten zuverlässig in einen UTC-DateTime-Wert um.

    .DESCRIPTION
    Diese Konvertierungsfunktion vereinheitlicht Zeitstempel aus Einladungen, Requests, Beziehungen und PIM-Zuweisungen
    (aus Master001 oder Member-Tenants) auf UTC, damit Ablauf- und Restlaufzeitvergleiche unabhängig von der lokalen
    Zeitzone des Operators stimmen. Sie arbeitet rein rechnerisch im Speicher, ruft Microsoft Graph nicht auf und
    verändert keinen Tenant-Zustand. Ungültige oder leere Eingaben ergeben $null statt einer Ausnahme.

    .PARAMETER Value
    Ein ISO-8601-Text, DateTime- oder DateTimeOffset-Wert aus einer Graph-Antwort. Darf $null sein.

    .OUTPUTS
    System.Nullable[System.DateTime]. Der Zeitpunkt in UTC oder $null, wenn kein gültiges Datum vorliegt.

    .NOTES
    Verwendet InvariantCulture und AssumeUniversal, damit kulturelle Datumseinstellungen des Betriebssystems keinen Einfluss haben.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) {
        return $null
    }

    # Bereits typisierte DateTimeOffset- und DateTime-Werte direkt ohne Textkonvertierung nach UTC überführen.
    if ($Value -is [DateTimeOffset]) {
        return $Value.UtcDateTime
    }

    if ($Value -is [DateTime]) {
        if ($Value.Kind -eq [DateTimeKind]::Unspecified) {
            return [DateTime]::SpecifyKind($Value, [DateTimeKind]::Utc)
        }

        return $Value.ToUniversalTime()
    }

    # Zeichenfolgen kulturunabhängig als UTC-Zeitpunkt parsen.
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
    Prüft, ob ein übergebener Tenant-Bezeichner syntaktisch eine gültige GUID oder ein gültiger FQDN ist.

    .DESCRIPTION
    Diese Validierungsfunktion sichert sämtliche Benutzereingaben und Konfigurationswerte für Master001 und
    Member-Tenants ab, bevor Tenant-IDs aufgelöst oder OData-Filter für Microsoft Graph zusammengesetzt werden. Sie
    wird vor jeder Sitzungsinitialisierung aufgerufen, arbeitet rein lokal ohne Microsoft-Graph-Aufruf und verändert
    keinen Zustand. Ungültige Zeichen oder Sonderzeichen führen zu $false.

    .PARAMETER Value
    Die zu prüfende Zeichenfolge (beispielsweise contoso.onmicrosoft.com oder eine Tenant-GUID).

    .OUTPUTS
    System.Boolean. $true bei gültigem FQDN oder gültiger GUID, andernfalls $false.

    .NOTES
    Schützt URL-Pfade und OData-Filterausdrücke vor fehlerhaften oder manipulierten Bezeichnern.
    #>
    param(
        [AllowNull()]
        [string] $Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $false
    }

    # Entweder eine 36-stellige GUID oder ein mehrteiliger DNS-Domänenname gemäß RFC-Längengrenzen.
    $fqdnPattern = '^(?=.{4,253}$)([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$'

    return ($Value -match $script:GuidPattern) -or ($Value -match $fqdnPattern)
}

function ConvertFrom-UnixTimeSeconds {
    <#
    .SYNOPSIS
    Rechnet numerische Unix-Sekunden aus JWT-Claims (iat und exp) in einen UTC-DateTime-Wert um.

    .DESCRIPTION
    Diese Hilfsfunktion wird von ConvertFrom-AccessToken beim Prüfen von Zugriffstokens für Master001 und Member-Tenants
    genutzt, um Ausstellungs- und Ablaufzeitpunkte des Tokens zu bestimmen. Sie arbeitet ausschließlich lokal im
    Arbeitsspeicher, ruft Microsoft Graph nicht auf und verändert keinen Zustand. Nicht konvertierbare Werte ergeben $null.

    .PARAMETER Value
    Die Anzahl der Sekunden seit dem 01.01.1970 00:00:00 UTC aus dem JWT-Payload. Darf $null sein.

    .OUTPUTS
    System.Nullable[System.DateTime]. Der entsprechende UTC-Zeitpunkt oder $null bei ungültiger Eingabe.

    .NOTES
    Grundlage für die Prüfung der Mindestrestlaufzeit einer Governance-Sitzung in Assert-SessionLifetime.
    #>
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string] $Value)) {
        return $null
    }

    # Unix-Sekunden über DateTimeOffset verlustfrei nach UTC wandeln.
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
    Formatiert einen UTC-Zeitpunkt für Operator-Meldungen gleichzeitig in UTC und in lokaler Ortszeit.

    .DESCRIPTION
    Diese Formatierungsfunktion bereitet Gültigkeits-, Ablauf- und Erstellungszeiten von PIM-Rollen, Einladungen und
    Governance-Beziehungen für Master001- und Member-Ausgaben lesbar auf. Sie wird in PIM-, Einladungs- und
    Beendigungsdialogen aufgerufen, arbeitet rein lokal ohne Microsoft-Graph-Aufruf und verändert keine Daten. Fehlt
    der Zeitwert, gibt sie das Wort unbekannt zurück.

    .PARAMETER Utc
    Der darzustellende UTC-Zeitpunkt. Darf $null sein.

    .OUTPUTS
    System.String. Text im Format yyyy-MM-dd HH:mm UTC (HH:mm Ortszeit) oder unbekannt.

    .NOTES
    Verhindert Fehlinterpretationen der Ablaufzeit durch die Zeitverschiebung zwischen Graph-UTC und Arbeitsplatz.
    #>
    param(
        [AllowNull()]
        [object] $Utc
    )

    if ($null -eq $Utc) {
        return 'unbekannt'
    }

    # UTC-Wert normieren und die lokale Uhrzeit zur Orientierung des Operators ergänzen.
    $utcTime = ([DateTime] $Utc).ToUniversalTime()

    return '{0:yyyy-MM-dd HH:mm} UTC ({1:HH:mm} Ortszeit)' -f $utcTime, $utcTime.ToLocalTime()
}

# ---------------------------------------------------------------------------
# Microsoft-Graph-Fehlerauswertung
# ---------------------------------------------------------------------------

function Get-GraphErrorText {
    <#
    .SYNOPSIS
    Fasst Ausnahmetext und Graph-Fehlerdetails eines PowerShell-ErrorRecords bereinigt in einer Zeichenfolge zusammen.

    .DESCRIPTION
    Diese Diagnosefunktion extrahiert bei fehlgeschlagenen Microsoft-Graph-Aufrufen (in Master001 oder im Member-Tenant)
    sowohl Exception.Message als auch ErrorDetails.Message und bereinigt das Ergebnis über Protect-SensitiveText. Sie
    wird von allen Wiederholungs-, Konflikt- und Fehlermeldungsprüfungen aufgerufen, führt selbst keinen Graph-Aufruf
    aus und verändert keinen Zustand.

    .PARAMETER ErrorRecord
    Der auszuwertende PowerShell-ErrorRecord aus einem fehlgeschlagenen Aufruf.

    .OUTPUTS
    System.String. Der zusammengeführte, von Tokenwerten bereinigte Fehlertext.

    .NOTES
    Stellt sicher, dass nachgelagerte Musterprüfungen (etwa auf HTTP 403, HTTP 409 oder Gruppenreplikation) den vollen Fehlertext sehen.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    # Ausnahmemeldung und optionalen JSON-Detailtext zusammenführen und von sensiblen Tokenmustern reinigen.
    $text = [string] $ErrorRecord.Exception.Message

    if ($ErrorRecord.ErrorDetails) {
        $text += ' ' + [string] $ErrorRecord.ErrorDetails.Message
    }

    return Protect-SensitiveText -Value $text
}

function Get-GraphHeaderValue {
    <#
    .SYNOPSIS
    Liest einen einzelnen HTTP-Antwortheader unabhängig von Groß-/Kleinschreibung und Containerform aus.

    .DESCRIPTION
    Diese Diagnosefunktion entnimmt aus der Antwort der AzureApiEngine technische Diagnoseheader wie request-id nach
    einem Microsoft-Graph-Fehler in Master001 oder einem Member-Tenant. Sie wird von Invoke-Graph aufgerufen, arbeitet
    rein im lokalen Speicher ohne Netzwerkzugriff und verändert keinen Zustand. Fehlt der Header, liefert sie eine
    leere Zeichenfolge.

    .PARAMETER Headers
    Die Header-Sammlung der HTTP-Antwort als IDictionary, PSObject oder Schlüssel-Wert-Aufzählung. Darf $null sein.

    .PARAMETER Name
    Der gesuchte Headername (beispielsweise request-id).

    .OUTPUTS
    System.String. Der gefundene Headerwert (mehrere Werte kommagetrennt) oder eine leere Zeichenfolge.

    .NOTES
    Unterstützt alle Darstellungsformen, die Engine-Antworten und Offline-Test-Stubs für Header liefern können.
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

    # Fall 1: Wörterbuch-Struktur fallunabhängig durchsuchen.
    if ($Headers -is [System.Collections.IDictionary]) {
        foreach ($key in $Headers.Keys) {
            if ([string] $key -ieq $Name) {
                return ([string[]] @($Headers[$key]) -join ',')
            }
        }
    }

    # Fall 2: PSObject-Eigenschaften fallunabhängig prüfen.
    $property = $Headers.PSObject.Properties | Where-Object { $_.Name -ieq $Name } | Select-Object -First 1

    if ($null -ne $property) {
        return ([string[]] @($property.Value) -join ',')
    }

    # Fall 3: Aufzählung von Key/Value-Paaren (etwa HttpHeaders) auswerten.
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
    Extrahiert den strukturierten Fehlercode (error.code) und die Fehlermeldung (error.message) einer Graph-Antwort.

    .DESCRIPTION
    Diese Diagnosefunktion zerlegt Fehlerkörper von Microsoft Graph nach fehlgeschlagenen Aufrufen gegen Master001 oder
    einen Member-Tenant in Code und Meldung. Sie wird von Invoke-Graph, Get-GraphFailureMessage, Get-PimFailureMessage
    und der Beendigungsprotokollierung genutzt, arbeitet rein im Arbeitsspeicher ohne Graph-Aufruf und verändert keinen
    Zustand. Ist der Antwortkörper kein JSON, greift sie kontrolliert auf den Rohtext oder FallbackMessage zurück.

    .PARAMETER Value
    Der Antwortkörper (PSObject, JSON-Text, HttpResponseMessage) oder ein ErrorRecord. Darf $null sein.

    .PARAMETER FallbackMessage
    Ersatzmeldung, falls im Fehlerobjekt keine eigene Nachricht enthalten ist.

    .OUTPUTS
    PSCustomObject mit den bereinigten Eigenschaften Code und Message.

    .NOTES
    Alle zurückgegebenen Felder durchlaufen Protect-SensitiveText, bevor sie ins Protokoll gelangen.
    #>
    param(
        [AllowNull()]
        [object] $Value,

        [string] $FallbackMessage = ''
    )

    $body = $Value

    # Rohtext aus ErrorRecord oder HttpResponseMessage gewinnen, falls noch kein geparstes Objekt vorliegt.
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

    # JSON-Zeichenfolgen in ein Objekt überführen; reiner Klartext wird direkt als Meldung zurückgegeben.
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

    # Sowohl verschachtelte Graph-Fehler ({ error: { code, message } }) als auch flache Fehlerobjekte unterstützen.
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
    Erzeugt aus HTTP-Statuscode, Graph-Fehlercode und Meldung einen standardisierten PowerShell-ErrorRecord.

    .DESCRIPTION
    Diese Hilfsfunktion verpackt fehlgeschlagene Microsoft-Graph-Antworten innerhalb von Invoke-Graph (für Master001
    und Member-Tenants) in einen einheitlichen ErrorRecord mit HttpRequestException und JSON-ErrorDetails. Sie führt
    keinen Netzwerkaufruf aus und verändert keinen Tenant-Zustand. Nachgelagerte Funktionen werten diesen ErrorRecord
    aus, um Drosselung, Berechtigungsfehler oder fachliche Ablehnungen zuverlässig zu unterscheiden.

    .PARAMETER StatusCode
    Der numerische HTTP-Statuscode der Microsoft-Graph-Antwort (beispielsweise 400, 403, 404, 409 oder 429).

    .PARAMETER Code
    Der von Microsoft Graph gelieferte Fehlercode aus error.code (optional).

    .PARAMETER Message
    Die aufbereitete Fehlermeldung einschließlich optionaler request-id.

    .OUTPUTS
    System.Management.Automation.ErrorRecord mit strukturierter Exception und JSON-ErrorDetails.

    .NOTES
    Invoke-Graph hinterlegt zusätzlich den numerischen Statuscode in Exception.Data['GraphStatusCode'].
    #>
    param(
        [Parameter(Mandatory)]
        [int] $StatusCode,

        [string] $Code,

        [string] $Message
    )

    # Sprechenden HTTP-Statusnamen bestimmen und Exception samt ErrorDetails für nachgelagerte Auswertungen aufbauen.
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
    Prüft, ob ein Microsoft-Graph-Fehler auf verweigerten Zugriff (HTTP 403 / Authorization_RequestDenied) hinweist.

    .DESCRIPTION
    Diese Prüffunktion erkennt fehlende Rollen oder fehlende Berechtigungen bei Aufrufen gegen Master001 oder einen
    Member-Tenant. Sie wird von Get-GraphFailureMessage aufgerufen, arbeitet rein auf dem übergebenen ErrorRecord im
    Speicher, ruft Microsoft Graph nicht auf und verändert keinen Zustand.

    .PARAMETER ErrorRecord
    Der zu untersuchende ErrorRecord einer fehlgeschlagenen Graph-Anfrage.

    .OUTPUTS
    System.Boolean. $true bei einem HTTP-403-Berechtigungsfehler, sonst $false.

    .NOTES
    Erkennt sowohl den numerischen Statuscode 403 als auch typische Graph-Fehlercodes wie Authorization_RequestDenied.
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
    Liest den von Invoke-Graph gespeicherten numerischen HTTP-Statuscode aus einem ErrorRecord aus.

    .DESCRIPTION
    Diese Hilfsfunktion liefert bei Fehlerbehandlungen in PIM-, Request- und Delegationspfaden (Master001 und Member)
    den exakten HTTP-Statuscode einer fehlgeschlagenen Microsoft-Graph-Anfrage. Sie arbeitet rein im Arbeitsspeicher
    ohne Graph-Aufruf und verändert keinen Zustand. Lag keine HTTP-Antwort vor, gibt sie 0 zurück.

    .PARAMETER ErrorRecord
    Der ErrorRecord, dessen Exception.Data auf den Schlüssel GraphStatusCode geprüft wird.

    .OUTPUTS
    System.Int32. Der HTTP-Statuscode (z. B. 400, 403, 409, 429) oder 0, wenn keine HTTP-Antwort vorlag.

    .NOTES
    Wird unter anderem genutzt, um beim Anlegen von Requests zwischen HTTP 403/429, HTTP 409 und Serverfehlern (5xx) zu trennen.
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
    Formuliert aus einem Graph-Fehler eine verständliche Operator-Meldung und ergänzt bei HTTP 403 gezielte Ursachenhinweise.

    .DESCRIPTION
    Diese Diagnosefunktion übersetzt technische Microsoft-Graph-Fehler aus Master001- oder Member-Aufrufen in präzise
    deutsche Fehlermeldungen für Protokoll und Ergebnisobjekte. Sie wird in allen Phasen- und Operator-Skripten im
    Fehlerfall aufgerufen, führt selbst keinen Graph-Aufruf aus und verändert keinen Zustand. Bei HTTP 403 hängt sie
    den kontextspezifischen Hinweis für Master001 oder den Member-Tenant an.

    .PARAMETER ErrorRecord
    Der aufgetretene Fehlerdatensatz aus Invoke-Graph oder einer nachgelagerten Funktion.

    .PARAMETER ForbiddenMessage
    Optionaler Zusatzhinweis zu erforderlichen Rollen und Token-Claims (wids), der bei HTTP 403 angehängt wird.

    .OUTPUTS
    System.String. Die lesbare, bereinigte Fehlermeldung für Konsole, Logdatei und Ergebnisobjekt.

    .NOTES
    Erhält error.code und error.message im Wortlaut, damit Support- und Berechtigungsanalysen eindeutig möglich bleiben.
    #>
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord,

        [string] $ForbiddenMessage = ''
    )

    # Den unveränderten ErrorRecord vor der Textumwandlung im Toolkit-Kontext sichern.
    Register-GovernanceOperationError -ErrorRecord $ErrorRecord

    # Eine an den originalen Fehler angehängte Fachmeldung enthält dieselbe Operatorinformation, ohne eine
    # zweite RuntimeException zu erzeugen oder die ursprüngliche Fehlerstelle zu verlieren.
    $exceptionData = $ErrorRecord.Exception.Data

    if ($null -ne $exceptionData -and $exceptionData.Contains('GovernanceFriendlyMessage')) {
        return (Protect-SensitiveText -Value $exceptionData['GovernanceFriendlyMessage']).Trim()
    }

    # Bei verweigertem Zugriff den Originalcode von Microsoft Graph mit den Rollenhinweisen des jeweiligen Tenants verbinden.
    if ($ForbiddenMessage -and (Test-GraphForbidden -ErrorRecord $ErrorRecord)) {
        $errorInfo = Get-GraphErrorInfo -Value $ErrorRecord
        $actual = "error.code='$($errorInfo.Code)', error.message='$($errorInfo.Message)'"

        return "Microsoft Graph meldet HTTP 403: $actual. Mögliche Ursachen (Hinweise): $ForbiddenMessage"
    }

    return (Get-GraphErrorText -ErrorRecord $ErrorRecord).Trim()
}

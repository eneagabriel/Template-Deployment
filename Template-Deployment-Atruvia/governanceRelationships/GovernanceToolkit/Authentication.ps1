#Requires -Version 7.6

<#
.SYNOPSIS
    Token-Prüfung, interaktive Browser-Anmeldung, Mandantentrennung und Sitzungssteuerung für Master001 und Member-Tenants.

.DESCRIPTION
    Dieses Modul stellt sämtliche Authentifizierungs- und Sitzungsfunktionen auf Basis der AzureApiEngine bereit. Es
    dekodiert JWT-Claims ausschließlich im Arbeitsspeicher, prüft Tenant-ID, delegierte Anmeldung und vorab erteilte
    Berechtigungsumfänge vor dem ersten Microsoft-Graph-Aufruf, verwaltet verschachtelte Master001- und Member-Sitzungen
    über Use-GovernanceSession und stellt gemeinsame Ausführungsrahmen für fokussierte Operator-Skripte bereit.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:GovernanceAuthenticationContexts = @{}

# ---------------------------------------------------------------------------
# In-Memory-Tokenauswertung und interaktive Browser-Anmeldung
# ---------------------------------------------------------------------------

function ConvertFrom-AccessToken {
    <#
    .SYNOPSIS
    Dekodiert die nicht geheimen Identitäts-, Berechtigungs- und Laufzeit-Claims eines JWT-Zugriffstokens im Speicher.

    .DESCRIPTION
    Diese Prüffunktion liest nach einer Anmeldung über die AzureApiEngine das Base64Url-kodierte Payload-Segment eines
    Zugriffstokens für Master001 oder einen Member-Tenant aus. Sie ermittelt TenantId (tid), HomeTenantId (zuerst aus
    idp, dann aus iss, ersatzweise tid für die GDAP-Delegationserkennung), Konto, Scopes (scp), Rollen-IDs (wids),
    Delegationskennzeichen sowie IssuedAt und Expires in UTC. Sie arbeitet rein im Arbeitsspeicher, speichert oder
    protokolliert niemals den Tokenwert, verändert keinen Tenant-Zustand und ruft Microsoft Graph nicht auf. Bei
    fehlerhaftem JWT-Format löst sie eine Ausnahme ohne Tokeninhalt aus.

    .PARAMETER AccessToken
    Das vollständige dreiteilige JWT-Zugriffstoken im Arbeitsspeicher.

    .OUTPUTS
    PSCustomObject mit TenantId, HomeTenantId, Account, PreferredUsername, ObjectId, ClientAppId, Scopes, Wids,
    IdType, IsDelegated, IssuedAt und Expires. Der rohe Tokenwert ist nie enthalten.

    .NOTES
    Der rohe Tokenwert wird weder zurückgegeben noch in Fehlermeldungen übernommen.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $AccessToken
    )

    # Zweites JWT-Segment (Payload) von Base64Url nach JSON überführen, ohne den Tokenwert in Fehlertexten preiszugeben.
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

    # Anmeldenamen in etablierter Claim-Reihenfolge ermitteln.
    $account = ''
    $preferredUsername = [string] (Get-SafeProperty -InputObject $payload -Name 'preferred_username')

    foreach ($claimName in @('upn', 'unique_name', 'preferred_username', 'email')) {
        $candidate = [string] (Get-SafeProperty -InputObject $payload -Name $claimName)

        if (-not [string]::IsNullOrWhiteSpace($candidate)) {
            $account = $candidate
            break
        }
    }

    # Berechtigungen, Heimat-Tenant (idp, ersatzweise iss für föderierte Konten), Rollen-IDs und Laufzeiten auslesen.
    $scopes = @(([string] (Get-SafeProperty -InputObject $payload -Name 'scp')) -split ' ' | Where-Object { $_ })
    $idType = [string] (Get-SafeProperty -InputObject $payload -Name 'idtyp')
    $tenantId = [string] (Get-SafeProperty -InputObject $payload -Name 'tid')
    $identityProvider = [string] (Get-SafeProperty -InputObject $payload -Name 'idp')
    $issuer = [string] (Get-SafeProperty -InputObject $payload -Name 'iss')
    $homeTenantId = if ([string]::IsNullOrWhiteSpace($identityProvider)) { $tenantId } else { '' }
    $homeTenantClaimPresent = $false
    $clientAppId = [string] (Get-SafeProperty -InputObject $payload -Name 'azp')

    if ([string]::IsNullOrWhiteSpace($clientAppId)) {
        $clientAppId = [string] (Get-SafeProperty -InputObject $payload -Name 'appid')
    }

    foreach ($homeTenantClaim in @($identityProvider, $issuer)) {
        if ([string]::IsNullOrWhiteSpace($homeTenantClaim)) {
            continue
        }

        $homeMatch = [regex]::Match($homeTenantClaim, '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}')

        if ($homeMatch.Success) {
            $homeTenantId = $homeMatch.Value.ToLowerInvariant()
            $homeTenantClaimPresent = $true
            break
        }
    }

    return [pscustomobject]@{
        TenantId     = $tenantId
        HomeTenantId = $homeTenantId
        HomeTenantClaimPresent = $homeTenantClaimPresent
        Account      = $account
        PreferredUsername = $preferredUsername
        ObjectId     = [string] (Get-SafeProperty -InputObject $payload -Name 'oid')
        ClientAppId  = $clientAppId
        Scopes       = [string[]] $scopes
        Wids         = [string[]] @(Get-SafeArray -InputObject $payload -Name 'wids')
        IdType       = $idType
        IsDelegated  = ($scopes.Count -gt 0) -and ($idType -ne 'app')
        IssuedAt     = ConvertFrom-UnixTimeSeconds -Value (Get-SafeProperty -InputObject $payload -Name 'iat')
        Expires      = ConvertFrom-UnixTimeSeconds -Value (Get-SafeProperty -InputObject $payload -Name 'exp')
    }
}

function Get-GovernanceTokenMetadata {
    <#
    .SYNOPSIS
    Liefert ausschließlich sichere, nicht geheime Metadaten des aktuell verwendeten Zugriffstokens.

    .DESCRIPTION
    Diese Diagnosehilfsfunktion liest für eine Governance-Sitzung Tenant-ID, Benutzerobjekt-ID, Benutzername, Client-
    Anwendung, Laufzeit, Rollen-IDs, Scopes und den logischen AzureApiEngine-Sitzungsnamen aus den bereits dekodierten
    Claims. Sie erhält niemals den rohen JWT-Wert, ruft Microsoft Graph nicht auf, verändert keinen Sitzungszustand und
    ist für Graph-Fehlerkontext und Offline-Verifikation bestimmt.

    .PARAMETER Session
    Die aktive oder zuletzt aktualisierte Governance-Sitzung.

    .OUTPUTS
    PSCustomObject mit SessionName/SessionKey, TenantFqdn, TenantId, HomeTenantId, ObjectId, PreferredUsername, ClientAppId,
    IssuedAt, Expires, Wids, Scopes sowie LoginHint-, SelectAccount- und Authentifizierungskontextstatus.

    .NOTES
    Das Ergebnis enthält absichtlich keinen AccessToken, Authorization-Header oder Engine-Cache-Inhalt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $claims = Get-SafeProperty -InputObject $Session -Name 'Claims'
    $sessionName = [string] (
        Get-SafeProperty -InputObject $Session -Name 'SessionName' -Default (
            '{0}:{1}' -f [string] $Session.Kind, [string] $Session.TenantFqdn
        )
    )

    return [pscustomobject]@{
        SessionName       = $sessionName
        SessionKey        = [string] (Get-SafeProperty -InputObject $Session -Name 'SessionKey')
        TenantFqdn        = [string] $Session.TenantFqdn
        TenantId          = [string] (Get-SafeProperty -InputObject $claims -Name 'TenantId')
        HomeTenantId      = [string] (Get-SafeProperty -InputObject $claims -Name 'HomeTenantId')
        ObjectId          = [string] (Get-SafeProperty -InputObject $claims -Name 'ObjectId')
        PreferredUsername = [string] (
            Get-SafeProperty -InputObject $claims -Name 'PreferredUsername' -Default (
                Get-SafeProperty -InputObject $claims -Name 'Account'
            )
        )
        Account           = [string] (Get-SafeProperty -InputObject $claims -Name 'Account')
        ClientAppId       = [string] (Get-SafeProperty -InputObject $claims -Name 'ClientAppId')
        IssuedAt          = Get-SafeProperty -InputObject $claims -Name 'IssuedAt'
        Expires           = Get-SafeProperty -InputObject $claims -Name 'Expires'
        Wids              = [string[]] @(Get-SafeArray -InputObject $claims -Name 'Wids')
        Scopes            = [string[]] @(Get-SafeArray -InputObject $claims -Name 'Scopes')
        AuthenticationHintSupplied = [bool] (Get-SafeProperty -InputObject $Session -Name 'AuthenticationHintSupplied' -Default $false)
        AuthenticationHintReason   = [string] (Get-SafeProperty -InputObject $Session -Name 'AuthenticationHintReason')
        ForceAccountSelection      = [bool] (Get-SafeProperty -InputObject $Session -Name 'ForceAccountSelection' -Default $false)
        AuthenticationContextState = [string] (Get-SafeProperty -InputObject $Session -Name 'AuthenticationContextState' -Default 'New')
        RoleName                   = [string] (Get-SafeProperty -InputObject $Session -Name 'RoleName')
        RoleTemplateId             = [string] (Get-SafeProperty -InputObject $Session -Name 'RoleDefinitionId')
        PimActivationId            = [string] (Get-SafeProperty -InputObject $Session -Name 'RoleActivationId')
        PimActivationStatus        = [string] (Get-SafeProperty -InputObject $Session -Name 'RoleActivationStatus')
        PimActivationStartUtc      = Get-SafeProperty -InputObject $Session -Name 'RoleActivationStartUtc'
        PimActivationEndUtc        = Get-SafeProperty -InputObject $Session -Name 'RoleActivationEndUtc'
    }
}

function Request-EngineToken {
    <#
    .SYNOPSIS
    Liest das gecachte MSAL-Token eines Tenants aus der Engine oder fordert über einen frischen Client ein neues Token an.

    .DESCRIPTION
    Diese Authentifizierungsfunktion greift auf den internen MSAL-Mechanismus der AzureApiEngine für Master001 oder
    einen Member-Tenant zu. Ohne -NewClient übergibt sie NullString als Redirect-URI, wodurch exakt derselbe MSAL-Client
    wie bei Connect-AzureApiEngine ohne erneute Eingabeaufforderung aus dem Arbeitsspeicher-Cache antwortet. Mit
    -NewClient wählt sie die abweichende Redirect-URI http://localhost, um nach einer PIM-Rollenaktivierung oder
    -Erneuerung eine echte zweite Browser-Anmeldung mit frischem Claim wids zu erzwingen. Sie ruft Microsoft Graph nicht
    auf und überträgt ein neues Token noch nicht in den Engine-Speicher (dies erfolgt erst nach Prüfung in
    Update-GovernanceSessionToken).

    .PARAMETER Engine
    Die laufende AzureApiEngine-Instanz.

    .PARAMETER TenantId
    Die aufgelöste Tenant-GUID von Master001 oder dem Member-Tenant.

    .PARAMETER NewClient
    Erzwingt über eine abweichende Redirect-URI einen neuen MSAL-Client ohne wiederverwendeten Token-Cache.

    .PARAMETER LoginHint
    Optionale UPN eines bereits für genau denselben Tenant bestätigten Kontos. Bei einer neuen Tenant-ID bleibt der Wert
    leer, damit Microsoft Entra die Kontoauswahl nicht mit einem anderen Member vorbelegt.

    .OUTPUTS
    PSCustomObject mit Entry und Claims oder $null, falls kein Token geliefert wurde.

    .NOTES
    Die Verwendung von [System.Management.Automation.Language.NullString]::Value ist zwingend, damit .NET echtes null statt leerer Zeichenfolge sieht.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $TenantId,

        [switch] $NewClient,

        [string] $LoginHint = ''
    )

    # Tenant-GUID normieren und Redirect-URI für Cache-Treffer (NullString) oder Neuausstellung wählen.
    $normalizedTenantId = ([guid] $TenantId).ToString('D')
    $redirectUri = if ($NewClient) {
        $script:LoopbackRedirectUri
    }
    else {
        [System.Management.Automation.Language.NullString]::Value
    }
    $scopes = [string[]] @($script:GraphDefaultScope)
    $loginHintValue = if ([string]::IsNullOrWhiteSpace($LoginHint)) { $null } else { $LoginHint }

    # Token über die MSAL-Schnittstelle der Engine anfordern und im Speicher dekodieren.
    $entry = $Engine.Msal.AcquireInteractiveAsync(
        $normalizedTenantId,
        $scopes,
        $script:GraphCliClientId,
        $redirectUri,
        $loginHintValue,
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
    Liefert die dekodierten JWT-Claims des aktuell in der Engine gehaltenen Tokens für einen Tenant.

    .DESCRIPTION
    Diese Hilfsfunktion wird unmittelbar nach Connect-AzureApiEngine in Connect-GovernanceTenant aufgerufen, um das
    ausgestellte Token für Master001 oder einen Member-Tenant ohne zweite Browser-Abfrage aus dem MSAL-Cache zu prüfen.
    Sie ruft Microsoft Graph nicht auf, verändert keinen Zustand und gibt niemals den rohen Tokenwert zurück.

    .PARAMETER Engine
    Die laufende AzureApiEngine-Instanz.

    .PARAMETER TenantId
    Die Tenant-GUID des angemeldeten Tenants.

    .PARAMETER LoginHint
    Das im unmittelbar vorausgehenden Connect-Schritt bestätigte Konto; nur für dieselbe Tenant-ID verwenden.

    .OUTPUTS
    PSCustomObject mit den dekodierten Claims aus ConvertFrom-AccessToken oder $null, falls kein Token vorliegt.

    .NOTES
    Baut auf Request-EngineToken ohne -NewClient auf.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [string] $TenantId,

        [string] $LoginHint = ''
    )

    $result = Request-EngineToken -Engine $Engine -TenantId $TenantId -LoginHint $LoginHint

    if ($null -eq $result) {
        return $null
    }

    return $result.Claims
}

function Assert-TokenIdentity {
    <#
    .SYNOPSIS
    Prüft nach jeder Anmeldung Tenant-Zugehörigkeit, delegierte Anmeldeart, stabile Token-Identität und Pflicht-Scopes.

    .DESCRIPTION
    Diese Sicherheitsprüfung schützt Master001- und Member-Sitzungen vor dem ersten Microsoft-Graph-Aufruf gegen
    Anmeldungen im falschen Tenant (insbesondere versehentliche Anmeldung am Master001 während einer Member-Anmeldung),
    gegen Anwendungstokens, gegen Identitätswechsel bei Zweitanmeldungen sowie gegen fehlende Administratoreinwilligungen.
    Eine Zweitanmeldung wird ausschließlich über oid und, wenn idp oder iss eine Tenant-GUID liefern, über den
    Heimat-Tenant verglichen; UPN, preferred_username und Anzeigenamen werden dafür nicht verwendet. Fehlt oid in
    einem der beiden Token, wird nur gewarnt und die stabile Identitätsbindung übersprungen. Sie arbeitet rein auf den
    im Speicher gelesenen Claims ohne Microsoft-Graph-Aufruf und verändert keinen Zustand.

    .PARAMETER Claims
    Die dekodierten Token-Claims aus ConvertFrom-AccessToken.

    .PARAMETER ExpectedTenantId
    Die erwartete Tenant-GUID der Sitzung.

    .PARAMETER TenantFqdn
    Der Domänenname des Ziel-Tenants für präzise Fehlermeldungen.

    .PARAMETER RequiredScopes
    Alle zwingend im Claim scp erwarteten Microsoft-Graph-Berechtigungen.

    .PARAMETER ForbiddenTenantId
    Bei Member-Sitzungen die Tenant-ID von Master001, um eine Verwechslung im Browser sofort abzufangen.

    .PARAMETER ExpectedAccount
    Kompatibilitätsparameter für vorhandene Aufrufer. Der Wert wird ausschließlich als Kennzeichen eines vorhandenen
    Kontokontexts behandelt und nie mit einem UPN, preferred_username oder Anzeigenamen des neuen Tokens verglichen.

    .PARAMETER ExpectedObjectId
    Optionale Benutzerobjekt-ID der Erstanmeldung. Sie wird bei einer Zweitanmeldung gegen den oid-Claim verglichen.

    .PARAMETER ExpectedHomeTenantId
    Optionale Heimat-Tenant-ID der Erstanmeldung aus idp beziehungsweise iss. Ist sie in beiden Tokens vorhanden, wird
    sie zusammen mit oid verglichen.

    .PARAMETER ExpectedHomeTenantClaimPresent
    Kennzeichnet, ob die Erstanmeldung idp oder iss mit einer Tenant-GUID enthalten hat. So wird ein ersatzweise aus
    tid übernommener HomeTenantId nicht fälschlich als expliziter Heimat-Tenant-Claim verglichen.

    .PARAMETER ExpectedClientAppId
    Optionale azp-/appid-Kennung der Erstanmeldung. Sie bindet die Zweitanmeldung an dieselbe Graph-Clientanwendung.

    .PARAMETER Reauthentication
    Kennzeichnet ausdrücklich eine zweite Anmeldung derselben Tenant-Sitzung. Fehlende stabile Identitätsclaims werden
    dabei nur gewarnt; andere Tenant-, Client- und Scope-Prüfungen bleiben unverändert blockierend.

    .OUTPUTS
    Kein Rückgabewert. Löst bei verletzter Identitäts- oder Scope-Bedingung eine Ausnahme aus.

    .NOTES
    Optionale Scopes (wie TenantGovernance-Relationship.ReadWrite.All im Member) gehören nicht zu RequiredScopes.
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

        [string] $ExpectedAccount = '',

        [string] $ExpectedObjectId = '',

        [string] $ExpectedHomeTenantId = '',

        [AllowNull()]
        [object] $ExpectedHomeTenantClaimPresent = $null,

        [string] $ExpectedClientAppId = '',

        [switch] $Reauthentication
    )

    $comparison = [System.StringComparison]::OrdinalIgnoreCase
    $tokenTenantId = [string] $Claims.TenantId
    $account = [string] $Claims.Account
    $shownTenantId = if ([string]::IsNullOrWhiteSpace($tokenTenantId)) { '(unbekannt)' } else { $tokenTenantId }

    # Versehentliche Anmeldung im Master001-Kontext statt im Member-Kontext und allgemeine Tenant-Abweichung abweisen.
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

    # Delegierte Benutzeranmeldung, lesbare Kontokennung und Kontokonsistenz bei Zweitanmeldung sicherstellen.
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

    # Zweitanmeldungen ausschließlich über die stabile Objektidentität und den Heimat-Tenant binden. ExpectedAccount
    # wird nur als Kompatibilitätskennzeichen für vorhandene Kontokontexte ausgewertet, nie mit einem Anzeigenamen oder
    # Login-Namen verglichen.
    $isReauthentication = (
        $Reauthentication -or
        -not [string]::IsNullOrWhiteSpace($ExpectedAccount) -or
        -not [string]::IsNullOrWhiteSpace($ExpectedObjectId) -or
        -not [string]::IsNullOrWhiteSpace($ExpectedHomeTenantId)
    )
    $currentObjectId = [string] (Get-SafeProperty -InputObject $Claims -Name 'ObjectId')
    $currentHomeTenantId = [string] (Get-SafeProperty -InputObject $Claims -Name 'HomeTenantId')
    $currentHomeTenantClaim = Get-SafeProperty -InputObject $Claims -Name 'HomeTenantClaimPresent'
    $currentHomeTenantWasClaimed = if ($currentHomeTenantClaim -is [bool]) {
        [bool] $currentHomeTenantClaim
    }
    else {
        -not [string]::IsNullOrWhiteSpace($currentHomeTenantId)
    }
    $expectedHomeTenantWasClaimed = if ($ExpectedHomeTenantClaimPresent -is [bool]) {
        [bool] $ExpectedHomeTenantClaimPresent
    }
    else {
        -not [string]::IsNullOrWhiteSpace($ExpectedHomeTenantId)
    }

    if ($isReauthentication) {
        if ([string]::IsNullOrWhiteSpace($ExpectedObjectId) -or [string]::IsNullOrWhiteSpace($currentObjectId)) {
            Write-Log -Level WARN -Message (
                "Für die erneute Anmeldung im Tenant '$TenantFqdn' fehlt in mindestens einem Token der oid-Claim. " +
                'Die stabile Identitätsbindung wird für diesen Versuch nicht geprüft; Tenant-, Scope-, Client- und ' +
                'Rollenvalidierung bleiben unverändert aktiv.'
            )
        }
        else {
            if (-not [string]::Equals($currentObjectId, $ExpectedObjectId, $comparison)) {
                throw (
                    "Die erneute Anmeldung im Tenant '$TenantFqdn' ($ExpectedTenantId) besitzt eine andere Benutzerobjekt-ID. " +
                    'Das Konto der Erstanmeldung wurde nicht zuverlässig bestätigt; der Tenant wird nicht weiterverarbeitet.'
                )
            }

            if (
                $expectedHomeTenantWasClaimed -and
                $currentHomeTenantWasClaimed -and
                -not [string]::IsNullOrWhiteSpace($ExpectedHomeTenantId) -and
                -not [string]::IsNullOrWhiteSpace($currentHomeTenantId) -and
                -not [string]::Equals($currentHomeTenantId, $ExpectedHomeTenantId, $comparison)
            ) {
                throw (
                    "Die erneute Anmeldung im Tenant '$TenantFqdn' ($ExpectedTenantId) stammt aus einem anderen " +
                    'Heimat-Tenant (idp/iss). Der Tenant wird nicht weiterverarbeitet.'
                )
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($ExpectedClientAppId) -and
        -not [string]::Equals([string] $Claims.ClientAppId, $ExpectedClientAppId, $comparison)) {
        throw (
            "Die erneute Anmeldung im Tenant '$TenantFqdn' ($ExpectedTenantId) wurde für eine andere Clientanwendung " +
            'ausgestellt. Der Tenant wird nicht weiterverarbeitet.'
        )
    }

    # Alle vorab durch Atruvia bereitzustellenden Pflichtberechtigungen im Token prüfen.
    $missingScopes = @($RequiredScopes | Where-Object { $Claims.Scopes -notcontains $_ })

    if ($missingScopes.Count -gt 0) {
        throw (
            "Voraussetzung nicht erfüllt: Im Tenant '$TenantFqdn' ($ExpectedTenantId) fehlen dem Token des Kontos " +
            "'$account' die vorab bereitgestellten Berechtigungen: $($missingScopes -join ', '). Die " +
            'Einwilligung wird vorab durch Atruvia bereitgestellt; das Skript fordert sie nicht an und erteilt ' +
            'sie nicht.'
        )
    }

    # Technische Bestätigung der erfolgreichen Tokenprüfung; die Zeilen erscheinen nur mit -Diagnostic.
    Write-GovernanceTrace -Category TOKEN -Message "Tenant-ID geprüft: $ExpectedTenantId"
    Write-GovernanceTrace -Category TOKEN -Message "Delegierte Benutzeranmeldung bestätigt"
    Write-GovernanceTrace -Category TOKEN -Message "Erforderliche Scopes vorhanden: $(@($RequiredScopes).Count)/$(@($RequiredScopes).Count)"
}

function Connect-GovernanceTenant {
    <#
    .SYNOPSIS
    Führt die interaktive Browser-Anmeldung über die AzureApiEngine für Master001 oder einen Member-Tenant durch.

    .DESCRIPTION
    Diese zentrale Anmeldefunktion öffnet bei Bedarf in allen Operator-Skripten die interaktive Anmeldung über
    Connect-AzureApiEngine, liest die Claims des ausgestellten Tokens im Arbeitsspeicher aus und verifiziert Tenant,
    delegiertes Benutzerkonto und Pflicht-Scopes über Assert-TokenIdentity. Sie arbeitet gegen den in Session hinterlegten
    Tenant (Master001 oder Member), übergibt einen LoginHint nur für eine bereits bekannte identische Tenant-ID und ruft
    noch keinen Microsoft-Graph-Endpunkt auf. Der LoginHint aus einem anderen Member wird niemals übernommen. Wird die
    Anmeldung abgebrochen, meldet die Engine einen anderen effektiven Tenant oder fehlt ein Pflicht-Scope, bricht sie mit
    einer klaren Fehlermeldung ab.

    .PARAMETER Session
    Das vorbereitete Sitzungsobjekt aus New-GovernanceSession, dessen Account und Claims nach erfolgreicher Prüfung gesetzt werden.

    .OUTPUTS
    Kein Rückgabewert. Aktualisiert Account, Claims und SignInCount direkt auf dem übergebenen Sitzungsobjekt.

    .NOTES
    Erhöht je Anmeldeversuch den globalen Anmeldezähler $script:SignInTotals für Master bzw. Member.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $claims = $null
    $failure = $null
    $connectedAccount = ''
    $Session.SignInCount++
    $script:SignInTotals[[string] $Session.Kind]++

    # Operator vor dem Öffnen des Systembrowsers deutlich auf Ziel-Tenant und erwartete Kontoart hinweisen.
    Write-GovernanceTrace -Category AUTH -Message (
        "Anmeldung am $($Session.Kind) $($Session.TenantFqdn): Bitte im Browser das Konto wählen und die " +
        'Anmeldung vollständig abschließen.'
    )
    Write-SignInNotice -Session $Session

    # Interaktive Anmeldung über die AzureApiEngine ausführen und anschließend die gecachten Token-Claims lesen.
    try {
        $connectCommand = Get-GovernanceEngineCommand -Name 'Connect-AzureApiEngine'
        $connectParameters = @{
            Engine   = $Session.Engine
            TenantId = $Session.TenantId
            ClientId = $script:GraphCliClientId
        }

        # Nur einen LoginHint aus dem zuvor gespeicherten Kontext exakt dieses Tenant-Schlüssels weitergeben. Auch ein
        # capability-safe Fallback eines älteren Engine-Builds darf keinen Kontohinweis eines anderen Members übernehmen.
        $previousContext = Get-SafeProperty -InputObject $Session -Name 'PreviousAuthenticationContext'
        $loginHint = [string] (Get-SafeProperty -InputObject $Session -Name 'LoginHint')
        $loginHintIsTenantLocal = (
            -not [string]::IsNullOrWhiteSpace($loginHint) -and
            $null -ne $previousContext -and
            [string]::Equals(
                [string] (Get-SafeProperty -InputObject $previousContext -Name 'SessionKey'),
                [string] $Session.SessionKey,
                [System.StringComparison]::Ordinal
            ) -and
            [string]::Equals(
                [string] (Get-SafeProperty -InputObject $previousContext -Name 'TenantId'),
                [string] $Session.TenantId,
                [System.StringComparison]::OrdinalIgnoreCase
            )
        )

        if ($loginHintIsTenantLocal) {
            $connectParameters.LoginHint = $loginHint
            $Session.AuthenticationHintSupplied = $true
        }
        elseif (
            [string] $Session.Kind -eq 'Member' -and
            [string] (Get-SafeProperty -InputObject $Session -Name 'AuthenticationContextState' -Default 'New') -eq 'New'
        ) {
            if ($connectCommand.Parameters.ContainsKey('ForceAccountSelection')) {
                $connectParameters.ForceAccountSelection = $true
                $Session.ForceAccountSelection = $true
            }
            else {
                $Session.ForceAccountSelection = $false
                Write-GovernanceTrace -Category AUTH -Message (
                    'Die geladene AzureApiEngine unterstützt den Parameter -ForceAccountSelection nicht; ' +
                    'es wird ohne diesen Parameter die bestehende interaktive Kontenauswahl verwendet.'
                )
            }
        }

        $connection = Invoke-GovernanceEngineCommand -Name 'Connect-AzureApiEngine' -Parameters $connectParameters -Command $connectCommand

        if ($null -ne $connection) {
            $effectiveTenant = [string] (Get-SafeProperty -InputObject $connection -Name 'EffectiveTenant')
            $effectiveTenantId = [guid]::Empty

            if (-not [string]::IsNullOrWhiteSpace($effectiveTenant) -and
                [guid]::TryParse($effectiveTenant, [ref] $effectiveTenantId) -and
                -not [string]::Equals($effectiveTenantId.ToString('D'), [string] $Session.TenantId, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw (
                    "AzureApiEngine meldete für '$($Session.TenantFqdn)' den effektiven Tenant '$effectiveTenant'; " +
                    "erwartet wird '$($Session.TenantId)'. Vor dem ersten Graph-Aufruf wurde abgebrochen."
                )
            }

            $connectedAccount = [string] (Get-SafeProperty -InputObject $connection -Name 'Account')
            $tenantLocalLoginHint = if ($loginHintIsTenantLocal) { $loginHint } else { '' }
            $readHint = if (-not [string]::IsNullOrWhiteSpace($connectedAccount)) {
                $connectedAccount
            }
            else {
                $tenantLocalLoginHint
            }

            if (-not [string]::IsNullOrWhiteSpace($readHint)) {
                $Session.AuthenticationHintSupplied = $true
                $Session.AuthenticationHintReason = if ([string]::IsNullOrWhiteSpace($tenantLocalLoginHint)) {
                    'Nach dem Connect nur das soeben im selben Tenant ausgewählte Konto beim Lesen des Engine-MSAL-Caches verwenden.'
                }
                else {
                    'Dasselbe bereits für diese Tenant-ID bestätigte Konto beim Engine-Cache-Lesen wiederverwenden.'
                }
            }

            $claims = Get-EngineTokenClaims -Engine $Session.Engine -TenantId $Session.TenantId -LoginHint $readHint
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

    # Identität und Pflichtberechtigungen prüfen, bevor die Sitzung als angemeldet markiert wird.
    $accountText = if ([string]::IsNullOrWhiteSpace($claims.Account)) { '(account unavailable)' } else { $claims.Account }
    $tenantText = if ([string]::IsNullOrWhiteSpace($claims.TenantId)) { '(tenant unavailable)' } else { $claims.TenantId }
    Write-GovernanceTrace -Category AUTH -Message "Tenant: $($Session.TenantFqdn) ($tenantText)"
    Write-GovernanceTrace -Category AUTH -Message "Konto bestätigt: $accountText"

    $identityParameters = @{
        Claims              = $claims
        ExpectedTenantId    = $Session.TenantId
        TenantFqdn          = $Session.TenantFqdn
        RequiredScopes      = $Session.RequiredScopes
        ForbiddenTenantId   = $Session.ForbiddenTenantId
        ExpectedObjectId    = [string] (Get-SafeProperty -InputObject $Session -Name 'ExpectedObjectId')
        ExpectedHomeTenantId = [string] (Get-SafeProperty -InputObject $Session -Name 'ExpectedHomeTenantId')
        ExpectedHomeTenantClaimPresent = Get-SafeProperty -InputObject $Session -Name 'ExpectedHomeTenantClaimPresent'
        ExpectedClientAppId = [string] (Get-SafeProperty -InputObject $Session -Name 'ExpectedClientAppId')
        Reauthentication   = (
            [string] (Get-SafeProperty -InputObject $Session -Name 'AuthenticationContextState' -Default 'New') -eq 'Reused'
        )
    }
    Assert-TokenIdentity @identityParameters

    $Session.Account = $claims.Account
    $Session.Claims = $claims
    $Session.ExpectedAccount = [string] $claims.Account
    $Session.ExpectedObjectId = [string] $claims.ObjectId
    $Session.ExpectedHomeTenantId = [string] $claims.HomeTenantId
    $Session.ExpectedHomeTenantClaimPresent = [bool] (Get-SafeProperty -InputObject $claims -Name 'HomeTenantClaimPresent' -Default (
            -not [string]::IsNullOrWhiteSpace([string] $claims.HomeTenantId)
        ))
    $Session.ExpectedClientAppId = [string] $claims.ClientAppId
    Save-GovernanceAuthenticationContext -Session $Session
    Write-Log -Symbol Done -Message "Angemeldet $accountText $($script:ConsoleDot) Tenant geprüft $($script:ConsoleDot) $(@($Session.RequiredScopes).Count) Scopes"
}

# ---------------------------------------------------------------------------
# Authentifizierungszustände je kanonischer Tenant-ID
# ---------------------------------------------------------------------------

function Get-GovernanceAuthenticationContextStore {
    <#
    .SYNOPSIS
    Liefert den gemeinsamen In-Memory-Speicher für sichere Authentifizierungsmetadaten je Tenant.

    .DESCRIPTION
    Diese lokale Hilfsfunktion verwendet im interaktiven Toolkit den MemberAuthenticationContexts-Speicher des
    persistenten Startup-Kontexts. In eigenständigen Skriptläufen nutzt sie den Reset-basierten Skriptspeicher. Der
    Speicher enthält niemals Access- oder Refresh-Tokens, jedoch die sichere Kontozuordnung, Scope/wids-Metadaten sowie
    die zuletzt geprüften Primär- und Beendigungsrollen eines konkreten Tenant-Schlüssels.

    .OUTPUTS
    System.Collections.IDictionary. Der Authentifizierungs-Kontextspeicher des aktuellen Laufs.

    .NOTES
    Der Schlüssel ist immer die kanonische Tenant-ID; ein Member-FQDN oder Kontodomain allein ist nicht maßgeblich.
    #>
    param()

    $toolkitContext = Get-GovernanceToolkitSessionContext

    if ($null -ne $toolkitContext) {
        $contexts = Get-SafeProperty -InputObject $toolkitContext -Name 'MemberAuthenticationContexts'

        if ($contexts -is [System.Collections.IDictionary]) {
            return $contexts
        }
    }

    return $script:GovernanceAuthenticationContexts
}

function Get-GovernanceAuthenticationContext {
    <#
    .SYNOPSIS
    Liest den gespeicherten sicheren Kontokontext ausschließlich für exakt denselben kanonischen Tenant-Schlüssel.

    .DESCRIPTION
    Diese Funktion trennt Kontoerwartungen zwischen Tenants: Ein Kontext aus Member002 ist unter dessen Tenant-ID
    gespeichert und wird bei Member001 nicht gefunden. Damit darf ein LoginHint nur innerhalb einer späteren
    Erst- oder Zweitanmeldung desselben Tenants verwendet werden. Sie liest keine Tokens und ruft keinen Graph-Endpunkt
    auf.

    .PARAMETER SessionKey
    Schlüssel im Format Member::<TenantId> oder Master::<TenantId>.

    .OUTPUTS
    PSCustomObject mit Account und sicheren Identitätsmetadaten oder $null bei neuer Tenant-ID.

    .NOTES
    Ein anderer UPN oder FQDN kann niemals durch eine partielle Zeichenkette auf denselben Kontext treffen.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $SessionKey
    )

    $store = Get-GovernanceAuthenticationContextStore

    if ($store.Contains($SessionKey)) {
        return $store[$SessionKey]
    }

    return $null
}

function Save-GovernanceAuthenticationContext {
    <#
    .SYNOPSIS
    Speichert die geprüfte Kontometadatenidentität nach erfolgreicher Anmeldung unter dem Tenant-spezifischen Schlüssel.

    .DESCRIPTION
    Diese rein lokale Funktion wird erst nach erfolgreicher Tenant-, Konto-, Scope- und wids-Prüfung aufgerufen. Sie
    hält sichere Rollen- und PIM-Zeitwerte getrennt je Tenant fest, jedoch niemals Access-/Refresh-Tokens. Beim Aufbau
    einer neuen aktiven Sitzung werden Rollenwerte nicht ungeprüft übernommen; sie dienen nur dem isolierten
    Tenant-Kontext und der Diagnose. Bei erneutem Besuch desselben Tenants kann nur dessen Account als LoginHint
    verwendet werden; ein Wechsel zu einer anderen Tenant-ID startet ohne Konto-Hinweis.

    .PARAMETER Session
    Die erfolgreich authentifizierte Master- oder Member-Sitzung.

    .OUTPUTS
    Kein Rückgabewert. Aktualisiert den sicheren Authentifizierungskontext des konkreten Tenants.

    .NOTES
    Die Engine behält Tokens bereits separat pro Tenant+Scope; dieser Kontext enthält ausschließlich Identitätsmetadata.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $claims = Get-SafeProperty -InputObject $Session -Name 'Claims'
    $context = [pscustomobject]@{
        SessionKey        = [string] $Session.SessionKey
        TenantId          = [string] $Session.TenantId
        TenantFqdn        = [string] $Session.TenantFqdn
        Account           = [string] $Session.Account
        PreferredUsername = [string] (Get-SafeProperty -InputObject $claims -Name 'PreferredUsername')
        ObjectId          = [string] (Get-SafeProperty -InputObject $claims -Name 'ObjectId')
        HomeTenantId      = [string] (Get-SafeProperty -InputObject $claims -Name 'HomeTenantId')
        HomeTenantClaimPresent = [bool] (Get-SafeProperty -InputObject $claims -Name 'HomeTenantClaimPresent' -Default $false)
        ClientAppId       = [string] (Get-SafeProperty -InputObject $claims -Name 'ClientAppId')
        IssuedAt          = Get-SafeProperty -InputObject $claims -Name 'IssuedAt'
        Expires           = Get-SafeProperty -InputObject $claims -Name 'Expires'
        Scopes            = [string[]] @(Get-SafeArray -InputObject $claims -Name 'Scopes')
        Wids              = [string[]] @(Get-SafeArray -InputObject $claims -Name 'Wids')
        RoleName                 = [string] $Session.RoleName
        RoleDefinitionId         = [string] $Session.RoleDefinitionId
        RoleActivated            = [bool] $Session.RoleActivated
        RoleDelegated            = [bool] $Session.RoleDelegated
        RoleStartUtc             = $Session.RoleStartUtc
        RoleEndUtc               = $Session.RoleEndUtc
        RoleExpirationUtc        = $Session.RoleExpirationUtc
        RoleAssignmentType       = [string] $Session.RoleAssignmentType
        RoleActivationId         = [string] (Get-SafeProperty -InputObject $Session -Name 'RoleActivationId')
        RoleActivationStatus     = [string] (Get-SafeProperty -InputObject $Session -Name 'RoleActivationStatus')
        RoleActivationRoleDefinitionId = [string] (Get-SafeProperty -InputObject $Session -Name 'RoleActivationRoleDefinitionId')
        RoleActivationStartUtc   = Get-SafeProperty -InputObject $Session -Name 'RoleActivationStartUtc'
        RoleActivationEndUtc     = Get-SafeProperty -InputObject $Session -Name 'RoleActivationEndUtc'
        RoleReady                = [bool] $Session.RoleReady
        TerminationRoleName          = [string] $Session.TerminationRoleName
        TerminationRoleDefinitionId  = [string] $Session.TerminationRoleDefinitionId
        TerminationRoleActivated     = [bool] $Session.TerminationRoleActivated
        TerminationRoleDelegated     = [bool] $Session.TerminationRoleDelegated
        TerminationRoleEndUtc        = $Session.TerminationRoleEndUtc
        TerminationRoleReady         = [bool] $Session.TerminationRoleReady
    }
    $store = Get-GovernanceAuthenticationContextStore
    $store[[string] $Session.SessionKey] = $context
    $script:GovernanceAuthenticationContexts[[string] $Session.SessionKey] = $context
}

# ---------------------------------------------------------------------------
# Mandantensitzungen, Kontextwechsel und Laufzeitprüfung
# ---------------------------------------------------------------------------

function New-GovernanceSession {
    <#
    .SYNOPSIS
    Erstellt ein isoliertes Sitzungsobjekt für Master001 oder einen Member-Tenant mit allen Rollen- und Statusfeldern.

    .DESCRIPTION
    Diese Fabrikmethode legt das Zustandsobjekt für eine Mandantensitzung an, das Engine-Referenz, normierte Tenant-ID,
    Pflicht- und Optional-Scopes sowie die Ergebnisse der PIM- oder Delegationsrollenprüfung (einschließlich der
    separaten Beendigungsrolle im Member) bündelt. Sie wird vor jeder Master001- und Member-Anmeldung aufgerufen,
    arbeitet rein im Arbeitsspeicher ohne Microsoft-Graph-Aufruf und speichert niemals den rohen Tokenwert.

    .PARAMETER Kind
    Die fachliche Rolle des Tenants in der Beziehung: Master (Master001) oder Member (Governed Tenant).

    .PARAMETER Engine
    Die aktive AzureApiEngine-Instanz dieses Laufs.

    .PARAMETER TenantFqdn
    Der primäre Domänenname (FQDN) des Tenants.

    .PARAMETER TenantId
    Die aufgelöste Tenant-GUID des Tenants.

    .PARAMETER RequiredScopes
    Die bei der Anmeldung zwingend geforderten Microsoft-Graph-Berechtigungen.

    .PARAMETER OptionalScopes
    Optionale Berechtigungen (wie TenantGovernance-Relationship.ReadWrite.All für Beendigungen im Member).

    .PARAMETER ForbiddenTenantId
    Für Member-Sitzungen die Tenant-ID von Master001 zur Abwehr einer Falschanmeldung.

    .OUTPUTS
    PSCustomObject. Das vollständig initialisierte Sitzungsobjekt für Use-GovernanceSession.

    .NOTES
    Enthält FallbackWarnedRoles als HashSet[string], damit Rückfall-Warnungen je Tenant nur einmal ausgegeben werden.
    Der SessionKey ist Member::<TenantId> bzw. Master::<TenantId>. Ein LoginHint wird nur aus einem zuvor erfolgreich
    gespeicherten Kontext mit exakt derselben kanonischen Tenant-ID geladen; Rollen- und Tokenzustand werden nie kopiert.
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

    $normalizedTenantId = ([guid] $TenantId).ToString('D')
    $sessionKey = "${Kind}::$normalizedTenantId"
    $authenticationContext = Get-GovernanceAuthenticationContext -SessionKey $sessionKey
    $loginHint = if ($null -ne $authenticationContext) {
        [string] $authenticationContext.Account
    }
    else {
        ''
    }
    $authenticationContextState = if ($null -ne $authenticationContext) { 'Reused' } else { 'New' }
    $loginHintReason = if ([string]::IsNullOrWhiteSpace($loginHint)) {
        'Neue Tenant-ID: keine Kontoerwartung aus einem anderen Member übernehmen.'
    }
    else {
        'Konto wurde bereits in diesem identischen Tenant-Kontext authentifiziert; nur derselbe Tenant darf den Hinweis nutzen.'
    }

    $expectedObjectId = if ($null -ne $authenticationContext) { [string] $authenticationContext.ObjectId } else { '' }
    $expectedHomeTenantId = if ($null -ne $authenticationContext) { [string] $authenticationContext.HomeTenantId } else { '' }
    $expectedHomeTenantClaimPresent = if ($null -ne $authenticationContext) {
        [bool] (Get-SafeProperty -InputObject $authenticationContext -Name 'HomeTenantClaimPresent' -Default (
                -not [string]::IsNullOrWhiteSpace($expectedHomeTenantId)
            ))
    }
    else {
        $false
    }
    $expectedClientAppId = if ($null -ne $authenticationContext) { [string] $authenticationContext.ClientAppId } else { '' }

    return [pscustomobject]@{
        Kind                        = $Kind
        SessionKey                  = $sessionKey
        SessionName                 = $sessionKey
        Engine                      = $Engine
        TenantFqdn                  = $TenantFqdn
        TenantId                    = $normalizedTenantId
        ForbiddenTenantId           = $ForbiddenTenantId
        RequiredScopes              = $RequiredScopes
        OptionalScopes              = $OptionalScopes
        Account                     = ''
        ExpectedAccount             = $loginHint
        ExpectedObjectId            = $expectedObjectId
        ExpectedHomeTenantId        = $expectedHomeTenantId
        ExpectedHomeTenantClaimPresent = $expectedHomeTenantClaimPresent
        ExpectedClientAppId         = $expectedClientAppId
        LoginHint                   = $loginHint
        AuthenticationHintSupplied  = -not [string]::IsNullOrWhiteSpace($loginHint)
        AuthenticationHintReason    = $loginHintReason
        ForceAccountSelection       = (
            $Kind -eq 'Member' -and [string]::IsNullOrWhiteSpace($loginHint)
        )
        AuthenticationContextState  = $authenticationContextState
        PreviousAuthenticationContext = $authenticationContext
        Claims                      = $null
        SignInCount                 = 0
        ForbiddenRetryRemaining     = 0
        RoleName                    = ''
        RoleDefinitionId            = ''
        RoleActivated               = $false
        RoleDelegated               = $false
        RoleStartUtc                = $null
        RoleEndUtc                  = $null
        RoleExpirationUtc           = $null
        RoleAssignmentType          = ''
        RoleActivationId            = if ($null -ne $authenticationContext) { [string] (Get-SafeProperty -InputObject $authenticationContext -Name 'RoleActivationId') } else { '' }
        RoleActivationStatus        = if ($null -ne $authenticationContext) { [string] (Get-SafeProperty -InputObject $authenticationContext -Name 'RoleActivationStatus') } else { '' }
        RoleActivationRoleDefinitionId = if ($null -ne $authenticationContext) { [string] (Get-SafeProperty -InputObject $authenticationContext -Name 'RoleActivationRoleDefinitionId') } else { '' }
        RoleActivationStartUtc      = if ($null -ne $authenticationContext) { Get-SafeProperty -InputObject $authenticationContext -Name 'RoleActivationStartUtc' } else { $null }
        RoleActivationEndUtc        = if ($null -ne $authenticationContext) { Get-SafeProperty -InputObject $authenticationContext -Name 'RoleActivationEndUtc' } else { $null }
        RoleAssignments             = @()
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
    Schaltet den aktiven Mandantenkontext für die Ausführung eines Skriptblocks sicher um und stellt ihn im finally wieder her.

    .DESCRIPTION
    Use-GovernanceSession ist der zentrale Mechanismus für die mehrinstanzenfähige Sitzungsführung zwischen Master001
    und Member-Tenants in einem einzigen Prozess. Sie aktiviert die übergebene Sitzung in $script:ActiveSession, führt
    den Skriptblock aus (dessen sämtliche Invoke-Graph-Aufrufe dadurch garantiert an diesen Tenant gehen) und stellt im
    finally-Block auch nach Ausnahmen zuverlässig die vorherige Sitzung wieder her. Sie selbst sendet keinen
    Microsoft-Graph-Aufruf.

    .PARAMETER Session
    Das zu aktivierende Master- oder Member-Sitzungsobjekt aus New-GovernanceSession.

    .PARAMETER ScriptBlock
    Der im Kontext dieser Sitzung auszuführende PowerShell-Skriptblock.

    .OUTPUTS
    System.Object. Die unveränderten Ausgaben des ausgeführten Skriptblocks.

    .NOTES
    Unterstützt beliebig verschachtelte Kontextwechsel (etwa kurze Master001-Prüfungen innerhalb einer offenen Member-Sitzung).
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [scriptblock] $ScriptBlock
    )

    # Pflichtfelder des Sitzungsobjekts vor der Aktivierung verifizieren.
    foreach ($propertyName in @('Engine', 'TenantId', 'TenantFqdn')) {
        if ($null -eq $Session.PSObject.Properties[$propertyName]) {
            throw "Ungültige Governance-Sitzung: Die Eigenschaft '$propertyName' fehlt."
        }
    }

    # Vorherige Sitzung sichern, neue Sitzung aktivieren und im finally-Block garantiert zurücksetzen.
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
    Prüft per Referenzvergleich, dass das übergebene Sitzungsobjekt exakt der aktuell aktiven Sitzung entspricht.

    .DESCRIPTION
    Diese Schutzfunktion sichert Funktionen mit explizitem Session-Parameter (wie Initialize-GovernanceRole,
    Invoke-MemberPhase1, Invoke-MemberPhase2 und Beendigungsfunktionen) dagegen ab, versehentlich außerhalb von
    Use-GovernanceSession oder im falschen Mandantenkontext (Master001 statt Member oder umgekehrt) aufgerufen zu
    werden. Sie arbeitet rein im Speicher ohne Microsoft-Graph-Aufruf und löst bei Abweichung sofort eine Ausnahme aus.

    .PARAMETER Session
    Das Sitzungsobjekt, das aktuell in $script:ActiveSession aktiv sein muss.

    .OUTPUTS
    Kein Rückgabewert. Bricht bei fehlender Referenzgleichheit mit einer Ausnahme ab.

    .NOTES
    Verhindert mandantenübergreifende Fehlzugriffe vor dem ersten HTTP-Request.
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
    Stellt sicher, dass die aktuell aktive Sitzung die erwartete Mandantenart (Master oder Member) besitzt.

    .DESCRIPTION
    Diese Schutzfunktion wird zu Beginn jeder fachlichen Graph-Funktion aufgerufen (z. B. Master für Template-,
    Beziehungs-, Einstellungs- und Request-Erstellungsaufrufe; Member für Einladungen, Request-Annahmen und
    Beendigungen). Sie prüft im Arbeitsspeicher ohne Microsoft-Graph-Aufruf, ob eine Sitzung aktiv ist und die passende
    Art (Master oder Member) aufweist, und verhindert andernfalls das Absenden der Anfrage mit einer klaren Ausnahme.

    .PARAMETER Kind
    Die zwingend erforderliche Sitzungsart: Master (Master001) oder Member (Governed Tenant).

    .PARAMETER Operation
    Name der aufrufenden Funktion für eine eindeutige Fehlermeldung.

    .OUTPUTS
    Kein Rückgabewert. Löst ohne passende aktive Sitzung eine Ausnahme aus.

    .NOTES
    Garantiert technisch, dass Master001-Endpunkte nie im Member und Member-Schreiboperationen nie im Master001 landen.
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

function Assert-GovernanceRequestAcceptanceSession {
    <#
    .SYNOPSIS
    Prüft unmittelbar vor einer Request-Annahme die native Member-Sitzung, den Scope und die ausgewählte TGA-Rolle.

    .DESCRIPTION
    Diese lokale Sicherheitsprüfung wird von Approve-GovernanceRequest vor der Bestätigung und dem PATCH aufgerufen.
    Sie bestätigt Tenant- und Kontogleichheit zwischen aktiver Member-Sitzung und Claims, die Berechtigung
    TenantGovernance-Request.ReadWrite.All sowie Tenant Governance Administrator im Claim wids. Global Administrator
    bleibt nur als bestehender Fallback zulässig; Tenant Governance Relationship Administrator wird für Request-
    Annahmen ausdrücklich weder verlangt noch ausgewählt. Es erfolgen keine Microsoft-Graph- und keine PIM-Aufrufe.

    .PARAMETER Session
    Die aktive Member-Sitzung, deren bereits aktualisiertes Engine-Token den Annahme-PATCH verwenden soll.

    .OUTPUTS
    PSCustomObject mit den sicheren Tokenmetadaten aus Get-GovernanceTokenMetadata.

    .NOTES
    Das Objekt enthält niemals den rohen Zugriffstoken oder einen Authorization-Header.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    Assert-ActiveSession -Session $Session
    Assert-SessionKind -Kind Member -Operation 'Approve-GovernanceRequest'

    $claims = Get-SafeProperty -InputObject $Session -Name 'Claims'

    if ($null -eq $claims) {
        throw "Die Member-Sitzung '$($Session.TenantFqdn)' besitzt keine geprüften Token-Claims."
    }

    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    if (-not [string]::Equals([string] $claims.TenantId, [string] $Session.TenantId, $comparison)) {
        throw (
            "Das aktuelle Zugriffstoken gehört nicht zum Member-Tenant '$($Session.TenantFqdn)' " +
            "($($Session.TenantId)); die Request-Annahme wird nicht gesendet."
        )
    }

    if ([string]::IsNullOrWhiteSpace([string] $Session.Account) -or
        -not [string]::Equals([string] $claims.Account, [string] $Session.Account, $comparison)) {
        throw (
            "Das aktuelle Zugriffstoken gehört nicht zum bestätigten Member-Konto '$($Session.Account)'; " +
            'die Request-Annahme wird nicht gesendet.'
        )
    }

    $requiredScope = 'TenantGovernance-Request.ReadWrite.All'
    $scopes = @(Get-SafeArray -InputObject $claims -Name 'Scopes')

    if ($null -ne $Session.Claims -and $scopes -notcontains $requiredScope) {
        throw "Für die Request-Annahme fehlt die Berechtigung '$requiredScope' im aktualisierten Member-Token."
    }

    $roleName = [string] $Session.RoleName
    $acceptedRoles = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)

    if (@($acceptedRoles | Where-Object {
                [string]::Equals([string] $_, $roleName, $comparison)
            }).Count -eq 0) {
        throw (
            "Für die Request-Annahme wurde die nicht vorgesehene Rolle '$roleName' ausgewählt. Erforderlich ist " +
            "'$($script:PrimaryGovernanceRoleName)' (Fallback '$($script:FallbackGovernanceRoleName)'), nicht " +
            "'$($script:TerminationRoleName)'."
        )
    }

    $roleId = [string] $Session.RoleDefinitionId
    $wids = @(Get-SafeArray -InputObject $claims -Name 'Wids')

    if ([string]::IsNullOrWhiteSpace($roleId) -or $wids -notcontains $roleId) {
        throw (
            "Die ausgewählte Rolle '$roleName' fehlt im Claim wids des aktualisierten Member-Tokens; die " +
            'Request-Annahme wird nicht gesendet.'
        )
    }

    return Get-GovernanceTokenMetadata -Session $Session
}

function Test-GovernanceAccess {
    <#
    .SYNOPSIS
    Prüft mit genau einem capability-spezifischen Graph-Leseaufruf die Freigabe der aktuellen fachlichen Operation.

    .DESCRIPTION
    Diese Prüffunktion verwendet für RequestAcceptance ausschließlich GET
    /v1.0/directory/tenantGovernance/governanceRequests, für RelationshipManagement ausschließlich GET
    /v1.0/directory/tenantGovernance/governanceRelationships, für InvitationManagement den Einladungsendpunkt und für
    RelationshipRead und ComparisonRead den Beziehungsendpunkt im Master sowie für TemplateManagement den
    Policy-Template-Endpunkt.
    GeneralGovernanceRead verwendet weiterhin den lesenden Settings-Endpunkt in Master001. Der Member-Filter verwendet
    immer governedTenantId. Request-Annahme verlangt
    TenantGovernance-Request.ReadWrite.All und die primäre Tenant Governance Administrator-Rolle (Global Administrator
    als bestehender Fallback); Tenant Governance Relationship Administrator wird hierfür weder geprüft noch aktiviert.
    Beendigungen verlangen separat die Relationship-ReadWrite-Berechtigung und die Beendigungsrolle. HTTP-Fehler
    werden samt originalem ErrorRecord in einem Statusobjekt zurückgegeben.

    .PARAMETER Session
    Die aktuell aktive Master- oder Member-Sitzung.

    .PARAMETER Capability
    Der konkrete Governance-Fachschritt: RequestAcceptance, RelationshipManagement, RelationshipRead, ComparisonRead,
    InvitationManagement, TemplateManagement oder GeneralGovernanceRead.

    .OUTPUTS
    PSCustomObject mit Capability, Method, Uri, RequiredScope, SupportedRoles, Success, StatusCode, Message und dem
    originalen ErrorRecord bei einem Graph-Fehler.

    .NOTES
    Wird bewusst höchstens einmal vor einer Aktivierung und einmal nach einem Token-Tausch aufgerufen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [ValidateSet('RequestAcceptance', 'MaintenanceRequestAcceptance', 'RelationshipManagement', 'RelationshipRead', 'ComparisonRead', 'MaintenanceUpdate', 'InvitationManagement', 'TemplateManagement', 'GeneralGovernanceRead')]
        [string] $Capability = 'GeneralGovernanceRead'
    )

    Assert-ActiveSession -Session $Session

    $uri = ''
    $requiredScope = ''
    $supportedRoles = @()
    $forbiddenMessage = ''
    $filter = "governedTenantId eq '$($Session.TenantId)'"
    $filteredQuery = [uri]::EscapeDataString($filter)

    # Pro fachlichem Vorgang ausschließlich den zugehörigen Graph-Endpunkt und dieselbe erforderliche Berechtigung wählen.
    switch ($Capability) {
        'RequestAcceptance' {
            if ($Session.Kind -ne 'Member') {
                throw 'RequestAcceptance kann nur in einer aktiven Member-Sitzung geprüft werden.'
            }

            $uri = '{0}?$filter={1}' -f $script:RequestsEndpoint, $filteredQuery
            $requiredScope = 'TenantGovernance-Request.ReadWrite.All'
            $supportedRoles = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
            $forbiddenMessage = $script:RequestAcceptanceForbiddenMessage
        }
        'MaintenanceRequestAcceptance' {
            if ($Session.Kind -ne 'Member') {
                throw 'MaintenanceRequestAcceptance kann nur in einer aktiven Member-Sitzung geprüft werden.'
            }

            $uri = '{0}?$filter={1}' -f $script:RequestsEndpoint, $filteredQuery
            $requiredScope = 'TenantGovernance-Request.ReadWrite.All'
            $supportedRoles = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
            $forbiddenMessage = $script:RequestAcceptanceForbiddenMessage
        }
        'RelationshipManagement' {
            if ($Session.Kind -ne 'Member') {
                throw 'RelationshipManagement kann nur in einer aktiven Member-Sitzung geprüft werden.'
            }

            $uri = '{0}?$filter={1}' -f $script:RelationshipsEndpoint, $filteredQuery
            $requiredScope = $script:TerminationScope
            $supportedRoles = @($script:TerminationRoleName, $script:FallbackGovernanceRoleName)
            $forbiddenMessage = (
                "Beziehungsverwaltung: $($script:TerminationScope) sowie Tenant Governance Relationship " +
                'Administrator (Fallback Global Administrator) sind erforderlich.'
            )
        }
        'InvitationManagement' {
            if ($Session.Kind -ne 'Member') {
                throw 'InvitationManagement kann nur in einer aktiven Member-Sitzung geprüft werden.'
            }

            $uri = '{0}?$filter={1}' -f $script:InvitationsEndpoint, $filteredQuery
            $requiredScope = 'TenantGovernance-Invitation.ReadWrite.All'
            $supportedRoles = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
            $forbiddenMessage = (
                'Einladungsverwaltung: TenantGovernance-Invitation.ReadWrite.All sowie Tenant Governance ' +
                'Administrator (Fallback Global Administrator) sind erforderlich.'
            )
        }
        'RelationshipRead' {
            if ($Session.Kind -ne 'Master') {
                throw 'RelationshipRead kann nur in der aktiven Master-Sitzung geprüft werden.'
            }

            $uri = $script:RelationshipsEndpoint
            $requiredScope = 'TenantGovernance-Relationship.Read.All'
            $supportedRoles = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
            $forbiddenMessage = (
                'Governance-Beziehungsinventar verweigert: TenantGovernance-Relationship.Read.All sowie ' +
                "Tenant Governance Administrator (Fallback '$($script:FallbackGovernanceRoleName)') sind erforderlich."
            )
        }
        'ComparisonRead' {
            if ($Session.Kind -ne 'Master') {
                throw 'ComparisonRead kann nur in der aktiven Master-Sitzung geprüft werden.'
            }

            $uri = $script:RelationshipsEndpoint
            $requiredScope = 'TenantGovernance-Relationship.Read.All'
            $supportedRoles = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
            $forbiddenMessage = (
                'Governance-Beziehungsabgleich verweigert: TenantGovernance-Relationship.Read.All sowie ' +
                "Tenant Governance Administrator (Fallback '$($script:FallbackGovernanceRoleName)') sind erforderlich."
            )
        }
        'MaintenanceUpdate' {
            if ($Session.Kind -ne 'Master') {
                throw 'MaintenanceUpdate kann nur in der aktiven Master-Sitzung geprüft werden.'
            }

            $uri = $script:RelationshipsEndpoint
            $requiredScope = 'TenantGovernance-Relationship.Read.All'
            $supportedRoles = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
            $forbiddenMessage = (
                'Governance-Beziehungsaktualisierung verweigert: TenantGovernance-Relationship.Read.All, ' +
                'TenantGovernance-Request.ReadWrite.All, TenantGovernance-PolicyTemplate.Read.All sowie ' +
                "Tenant Governance Administrator (Fallback '$($script:FallbackGovernanceRoleName)') sind erforderlich."
            )
        }
        'TemplateManagement' {
            if ($Session.Kind -ne 'Master') {
                throw 'TemplateManagement kann nur in der aktiven Master-Sitzung geprüft werden.'
            }

            $uri = $script:PolicyTemplatesEndpoint
            $requiredScope = 'TenantGovernance-PolicyTemplate.Read.All'
            $supportedRoles = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
            $forbiddenMessage = (
                'Governance-Template-Lesezugriff verweigert: TenantGovernance-PolicyTemplate.Read.All sowie ' +
                "Tenant Governance Administrator (Fallback '$($script:FallbackGovernanceRoleName)') sind erforderlich."
            )
        }
        default {
            if ($Session.Kind -eq 'Member') {
                $uri = '{0}?$filter={1}' -f $script:InvitationsEndpoint, $filteredQuery
                $requiredScope = 'TenantGovernance-Invitation.ReadWrite.All'
                $supportedRoles = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
                $forbiddenMessage = $script:MemberForbiddenMessage
            }
            else {
                $uri = $script:SettingsEndpoint
                $requiredScope = 'TenantGovernance-Setting.Read.All'
                $supportedRoles = @($script:PrimaryGovernanceRoleName, $script:FallbackGovernanceRoleName)
                $forbiddenMessage = $script:MasterForbiddenMessage
            }
        }
    }

    $scopes = @(Get-SafeArray -InputObject $Session.Claims -Name 'Scopes')

    if ($null -ne $Session.Claims -and $scopes -notcontains $requiredScope) {
        return [pscustomobject]@{
            Capability     = $Capability
            Method         = 'GET'
            Uri            = $uri
            RequiredScope  = $requiredScope
            SupportedRoles = [string[]] $supportedRoles
            Success        = $false
            StatusCode     = 0
            Message        = "Die Berechtigung '$requiredScope' fehlt im aktuellen Zugriffstoken."
            ErrorRecord    = $null
        }
    }

    try {
        $null = Invoke-Graph -Method GET -Uri $uri
    }
    catch {
        return [pscustomobject]@{
            Capability     = $Capability
            Method         = 'GET'
            Uri            = $uri
            RequiredScope  = $requiredScope
            SupportedRoles = [string[]] $supportedRoles
            Success        = $false
            StatusCode     = Get-GraphStatusCode -ErrorRecord $_
            Message        = Get-GraphFailureMessage -ErrorRecord $_ -ForbiddenMessage $forbiddenMessage
            ErrorRecord    = $_
        }
    }

    return [pscustomobject]@{
        Capability     = $Capability
        Method         = 'GET'
        Uri            = $uri
        RequiredScope  = $requiredScope
        SupportedRoles = [string[]] $supportedRoles
        Success        = $true
        StatusCode     = 200
        Message        = ''
        ErrorRecord    = $null
    }
}

function Get-GovernanceRolePropagationState {
    <#
    .SYNOPSIS
    Prüft rein lokal, ob für ein erwartetes Rollen-Token der begrenzte PIM-Propagationsretry zulässig ist.

    .DESCRIPTION
    Diese Schutzfunktion erlaubt den Retry ausschließlich für eine erfolgreich mit Status Provisioned festgestellte
    PIM-Aktivierung, wenn dieselbe Rollentemplate-ID und ein noch gültiges Aktivierungszeitfenster vorliegen. Sie liest
    keine Graph-Ressource und verändert weder Token noch Sitzungsstatus. Falscher Tenant, Konto oder Scope wird nicht
    hier behandelt, sondern vor dem wids-Retry durch Assert-TokenIdentity sofort abgelehnt.

    .PARAMETER Session
    Die aktuelle Master- oder Member-Sitzung mit gespeicherten sicheren PIM-Metadaten.

    .PARAMETER RoleEntry
    Erwarteter Rolleneintrag mit RoleDefinitionId.

    .OUTPUTS
    PSCustomObject mit Eligible, ActivationId, Status, RoleDefinitionId, StartUtc und EndUtc.

    .NOTES
    Ein fehlender oder abgelaufener Aktivierungsstatus führt bewusst zu einem einzigen herkömmlichen Tokenversuch.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $RoleEntry
    )

    $activationId = [string] (Get-SafeProperty -InputObject $Session -Name 'RoleActivationId')
    $activationStatus = [string] (Get-SafeProperty -InputObject $Session -Name 'RoleActivationStatus')
    $activationRoleId = [string] (Get-SafeProperty -InputObject $Session -Name 'RoleActivationRoleDefinitionId')
    $startUtc = Get-SafeProperty -InputObject $Session -Name 'RoleActivationStartUtc'
    $endUtc = Get-SafeProperty -InputObject $Session -Name 'RoleActivationEndUtc'
    $sameRole = [string]::Equals(
        $activationRoleId,
        [string] $RoleEntry.RoleDefinitionId,
        [System.StringComparison]::OrdinalIgnoreCase
    )
    $withinWindow = $false

    if ($null -ne $startUtc -and $null -ne $endUtc) {
        $now = [DateTime]::UtcNow
        $withinWindow = (
            $now -ge ([DateTime] $startUtc).ToUniversalTime() -and
            $now -lt ([DateTime] $endUtc).ToUniversalTime()
        )
    }

    return [pscustomobject]@{
        Eligible        = (
            $sameRole -and
            [string]::Equals($activationStatus, 'Provisioned', [System.StringComparison]::OrdinalIgnoreCase) -and
            $withinWindow
        )
        ActivationId   = $activationId
        Status         = $activationStatus
        RoleDefinitionId = $activationRoleId
        StartUtc       = $startUtc
        EndUtc         = $endUtc
    }
}

function New-GovernanceRolePropagationException {
    <#
    .SYNOPSIS
    Erzeugt eine sichere technische oder fachlich ausstehende Ausnahme für verzögerte PIM-Rollenpropagation.

    .DESCRIPTION
    Diese rein lokale Fabrik trägt ausschließlich sichere Token- und PIM-Metadaten in Exception.Data ein. Der Operator
    oder die fokussierte Onboarding-Orchestrierung kann damit PendingOnboarding mit Reason RolePropagationPending von
    einem ausgeschöpften technischen Fehler trennen. Access-Token, Refresh-Token und Authorization-Header werden nie
    gespeichert oder ausgegeben.

    .PARAMETER Message
    Bereinigte Fehlermeldung oder ausstehender Grund.

    .PARAMETER Session
    Die aktuelle Tenant-Sitzung.

    .PARAMETER Claims
    Die Claims des gerade ausgestellten, noch nicht übernommenen Tokens.

    .PARAMETER RoleEntry
    Erwartete PIM-Rolle.

    .PARAMETER Attempt
    Nummer des letzten Tokenversuchs.

    .PARAMETER MaximumAttempts
    Maximale Versuchsanzahl.

    .PARAMETER Pending
    Kennzeichnet eine bewusste Operatorpause beziehungsweise nicht interaktive Propagationsausholung ohne technischen Fehler.

    .OUTPUTS
    System.InvalidOperationException mit tokenfreien sicheren Diagnosedaten.

    .NOTES
    GovernanceRolePropagationPending und GovernanceReason dienen der fachlichen Ergebnisabbildung; Tokeninhalte dürfen
    niemals in Exception.Data gespeichert werden.
    #>
    param(
        [Parameter(Mandatory)]
        [string] $Message,

        [Parameter(Mandatory)]
        [object] $Session,

        [AllowNull()]
        [object] $Claims = $null,

        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [Parameter(Mandatory)]
        [int] $Attempt,

        [Parameter(Mandatory)]
        [int] $MaximumAttempts,

        [switch] $Pending
    )

    $metadata = Get-GovernanceTokenMetadata -Session $Session

    if ($null -ne $Claims) {
        $metadata.TenantId = [string] (Get-SafeProperty -InputObject $Claims -Name 'TenantId')
        $metadata.HomeTenantId = [string] (Get-SafeProperty -InputObject $Claims -Name 'HomeTenantId')
        $metadata.ObjectId = [string] (Get-SafeProperty -InputObject $Claims -Name 'ObjectId')
        $metadata.PreferredUsername = [string] (Get-SafeProperty -InputObject $Claims -Name 'PreferredUsername')
        $metadata.Account = [string] (Get-SafeProperty -InputObject $Claims -Name 'Account')
        $metadata.ClientAppId = [string] (Get-SafeProperty -InputObject $Claims -Name 'ClientAppId')
        $metadata.IssuedAt = Get-SafeProperty -InputObject $Claims -Name 'IssuedAt'
        $metadata.Expires = Get-SafeProperty -InputObject $Claims -Name 'Expires'
        $metadata.Wids = [string[]] @(Get-SafeArray -InputObject $Claims -Name 'Wids')
        $metadata.Scopes = [string[]] @(Get-SafeArray -InputObject $Claims -Name 'Scopes')
    }

    $metadata | Add-Member -MemberType NoteProperty -Name 'RefreshAttempt' -Value $Attempt
    $metadata | Add-Member -MemberType NoteProperty -Name 'MaximumRefreshAttempts' -Value $MaximumAttempts
    $metadata | Add-Member -MemberType NoteProperty -Name 'ExpectedRoleWidsPresent' -Value (
        @(Get-SafeArray -InputObject $Claims -Name 'Wids') -contains [string] $RoleEntry.RoleDefinitionId
    )
    $exception = [System.InvalidOperationException]::new($Message)
    $exception.Data['GovernanceRolePropagationPending'] = [bool] $Pending
    $exception.Data['GovernanceReason'] = if ($Pending) { 'RolePropagationPending' } else { '' }
    $exception.Data['GovernanceTokenMetadata'] = $metadata
    $exception.Data['GovernanceFriendlyMessage'] = Protect-SensitiveText -Value $Message

    return $exception
}

function Update-GovernanceSessionToken {
    <#
    .SYNOPSIS
    Führt nach einer PIM-Rollenaktivierung oder -Erneuerung eine begrenzte Token-Neuausstellung durch und übernimmt das Token erst nach Rollensichtbarkeit.

    .DESCRIPTION
    Da Verzeichnisrollen im JWT-Claim wids nur bei der Tokenausstellung eingetragen werden, fordert diese Funktion ein
    frisches Token über Request-EngineToken -NewClient an. Tenant, Konto, Objekt-ID, Client-App und Pflicht-Scopes werden
    bei jedem Versuch strikt geprüft. Nur wenn eine Rolle in dieser Sitzung nachweislich mit Status Provisioned und noch
    innerhalb ihres Aktivierungszeitfensters vorliegt und ausschließlich der wids-Claim fehlt, darf der Operator nach
    einer informierten W/R/A-Auswahl weitere Tokenanmeldungen auslösen. Maximal drei Tokenversuche sind zulässig; die
    PIM-Aktivierung wird dabei nie wiederholt. Nicht interaktive Aufrufe eröffnen keine Folgeanmeldung, sondern liefern
    einen sicheren Pending-Grund.

    .PARAMETER Session
    Die zu aktualisierende Master- oder Member-Sitzung.

    .PARAMETER RoleEntry
    Der Rolleneintrag (mit RoleName und RoleDefinitionId), der zwingend im neuen Claim wids enthalten sein muss.

    .PARAMETER AdditionalRoleEntry
    Optionale zusätzliche Rolleneinträge (etwa die Rolle zum Beenden im Member), deren Fehlen gemeldet, aber nicht als Totalabbruch gewertet wird.

    .PARAMETER AfterRenewal
    Kennzeichnet eine Zweitanmeldung unmittelbar nach der Erneuerung einer bald ablaufenden PIM-Rolle.

    .PARAMETER RenewedRoleName
    Optionaler Anzeigename der erneuerten Rolle, falls eine zusätzliche Beendigungsrolle erneuert wurde.

    .PARAMETER MaximumRolePropagationAttempts
    Maximale Anzahl frisch angeforderter Tokens nach erfolgreicher PIM-Aktivierung (Standard 3).

    .PARAMETER RolePropagationWaitSeconds
    Verzögerung für die Operatorauswahl W vor dem nächsten Tokenversuch (Standard 10 Sekunden).

    .PARAMETER HostUi
    Optionale Host-UI für Offline-Tests; in direkter interaktiver Nutzung wird $Host.UI verwendet.

    .OUTPUTS
    PSCustomObject mit MissingAdditional, RolePropagationAttempts und MaximumRolePropagationAttempts.

    .NOTES
    Das gehaltene Token in der Engine bleibt unangetastet, solange kein Versuch alle Prüfungen bestanden hat. Falscher
    Tenant, falsches Konto, fehlender Scope und Authentifizierungsfehler werden nie als Propagationsretry behandelt.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $RoleEntry,

        [object[]] $AdditionalRoleEntry = @(),

        [switch] $AfterRenewal,

        [string] $RenewedRoleName = '',

        [ValidateRange(1, 3)]
        [int] $MaximumRolePropagationAttempts = 3,

        [ValidateRange(1, 300)]
        [int] $RolePropagationWaitSeconds = 10,

        [AllowNull()]
        [object] $HostUi = $null
    )

    $fqdn = $Session.TenantFqdn
    $roleText = [string] $RoleEntry.RoleName
    $renewedText = if ($RenewedRoleName) { $RenewedRoleName } else { $roleText }
    $additional = @($AdditionalRoleEntry | Where-Object { $null -ne $_ })
    $result = $null
    $propagationState = Get-GovernanceRolePropagationState -Session $Session -RoleEntry $RoleEntry
    $maximumAttempts = if ($propagationState.Eligible) { $MaximumRolePropagationAttempts } else { 1 }
    $attempt = 0
    $claims = $null

    # Nur Tokenanmeldungen wiederholen. PIM-POSTs, Rollenauswahl, Einladung und Requests liegen vollständig außerhalb.
    for ($attempt = 1; $attempt -le $maximumAttempts; $attempt++) {
        $failure = $null
        $Session.SignInCount++
        $script:SignInTotals[[string] $Session.Kind]++

        $reasonText = if ($AfterRenewal) {
            "Die Rolle '$renewedText' in '$fqdn' wurde erneuert; das gehaltene Token stammt aus der alten Aktivierung."
        }
        elseif ($attempt -gt 1) {
            "Die erfolgreich aktivierte Rolle '$roleText' fehlt im zuvor ausgestellten Token weiterhin im Claim wids."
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

        $attemptText = if ($attempt -eq 1) {
            'Zweite Anmeldung'
        }
        else {
            "Tokenanmeldung ${attempt}/$maximumAttempts"
        }
        Write-GovernanceTrace -Category AUTH -Message (
            "${reasonText} ${attemptText}: Bitte im Browser mit demselben Konto '$($Session.Account)' anmelden und " +
            'die Anmeldung vollständig abschließen.'
        )
        $noticeReason = if ($AfterRenewal) {
            'Die Rolle wurde erneuert; das gehaltene Token stammt aus der alten Aktivierung.'
        }
        elseif ($attempt -gt 1) {
            "PIM-Rolle erfolgreich aktiviert; Tokenversuch $attempt von $maximumAttempts."
        }
        else {
            'Das gehaltene Token enthält die Rolle noch nicht (Claim wids).'
        }
        Write-SignInNotice -Session $Session -Second -Reason $noticeReason

        # Neues Token nur erwerben; eine PIM-Aktivierungsanforderung ist in diesem Pfad technisch ausgeschlossen.
        try {
            $Session.AuthenticationHintSupplied = -not [string]::IsNullOrWhiteSpace([string] $Session.Account)
            $Session.AuthenticationHintReason = 'PIM-Neuanmeldung innerhalb desselben Tenant-Kontexts: dasselbe Konto wiederverwenden.'
            $result = Request-EngineToken -Engine $Session.Engine -TenantId $Session.TenantId -NewClient -LoginHint $Session.Account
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

            $attemptLead = if ($attempt -eq 1) {
                'Die zweite Anmeldung'
            }
            else {
                "Die Tokenanmeldung $attempt von $maximumAttempts"
            }

            throw (
                "$attemptLead am Tenant '$fqdn' ($($Session.TenantId)) wurde nicht abgeschlossen; es wurde kein Token " +
                "ausgestellt. Der Tenant wird nicht weiterverarbeitet. $detail"
            )
        }

        # Jeder Tokenversuch muss vor jeder wids-Entscheidung Tenant, Konto und Pflicht-Scopes bestehen.
        $claims = $result.Claims
        $accountText = if ([string]::IsNullOrWhiteSpace($claims.Account)) { '(account unavailable)' } else { $claims.Account }
        $tenantText = if ([string]::IsNullOrWhiteSpace($claims.TenantId)) { '(tenant unavailable)' } else { $claims.TenantId }
        Write-GovernanceTrace -Category AUTH -Message "Tenant: $fqdn ($tenantText)"
        Write-GovernanceTrace -Category AUTH -Message "Konto bestätigt: $accountText"
        $identityParameters = @{
            Claims              = $claims
            ExpectedTenantId    = $Session.TenantId
            TenantFqdn          = $fqdn
            RequiredScopes      = $Session.RequiredScopes
            ForbiddenTenantId   = $Session.ForbiddenTenantId
            ExpectedObjectId    = [string] (Get-SafeProperty -InputObject $Session.Claims -Name 'ObjectId')
            ExpectedHomeTenantId = [string] (Get-SafeProperty -InputObject $Session.Claims -Name 'HomeTenantId')
            ExpectedHomeTenantClaimPresent = [bool] (Get-SafeProperty -InputObject $Session.Claims -Name 'HomeTenantClaimPresent' -Default (
                    -not [string]::IsNullOrWhiteSpace([string] $Session.Claims.HomeTenantId)
                ))
            ExpectedClientAppId = [string] (Get-SafeProperty -InputObject $Session.Claims -Name 'ClientAppId')
            Reauthentication     = $true
        }
        Assert-TokenIdentity @identityParameters

        if (@(Get-SafeArray -InputObject $claims -Name 'Wids') -contains [string] $RoleEntry.RoleDefinitionId) {
            break
        }

        $propagationState = Get-GovernanceRolePropagationState -Session $Session -RoleEntry $RoleEntry

        if (-not $propagationState.Eligible) {
            $message = (
                "Die Rolle '$roleText' fehlt auch nach der zweiten Anmeldung im Claim wids des Tokens für '$fqdn'. Der " +
                'Tenant wird nicht weiterverarbeitet (Failed). Mögliche Ursachen: Die Aktivierung ist noch nicht ' +
                'wirksam, oder die Zuweisung wirkt nicht im Token.'
            )
            throw (New-GovernanceRolePropagationException -Message $message -Session $Session -Claims $claims -RoleEntry $RoleEntry -Attempt $attempt -MaximumAttempts $maximumAttempts)
        }

        if ($attempt -ge $maximumAttempts) {
            $message = (
                "Die Rolle '$roleText' fehlt nach $maximumAttempts Tokenversuchen weiterhin im Claim wids des Tokens für " +
                "'$fqdn'. Die PIM-Aktivierung wird nicht wiederholt; der Tenant wird nicht weiterverarbeitet (Failed)."
            )
            throw (New-GovernanceRolePropagationException -Message $message -Session $Session -Claims $claims -RoleEntry $RoleEntry -Attempt $attempt -MaximumAttempts $maximumAttempts)
        }

        $interactiveDecision = $null -ne $HostUi -or (Test-InteractiveHost)

        if (-not $interactiveDecision) {
            $message = (
                "Die Rolle '$roleText' fehlt auch nach der zweiten Anmeldung im Claim wids des Tokens für '$fqdn'. " +
                'In einer nicht interaktiven Sitzung wird kein weiteres Browserfenster geöffnet; die Aktivierung wurde ' +
                'nicht wiederholt.'
            )
            throw (New-GovernanceRolePropagationException -Message $message -Session $Session -Claims $claims -RoleEntry $RoleEntry -Attempt $attempt -MaximumAttempts $maximumAttempts)
        }

        $decisionParameters = @{
            RoleEntry          = $RoleEntry
            TenantFqdn         = $fqdn
            Account            = [string] $Session.Account
            ActivationStartUtc = $propagationState.StartUtc
            ActivationEndUtc   = $propagationState.EndUtc
            Attempt            = $attempt
            MaximumAttempts    = $maximumAttempts
            HostUi             = $HostUi
        }
        $decision = Read-GovernanceRolePropagationDecision @decisionParameters

        if ($decision -eq 'Abort') {
            $message = (
                "Die PIM-Rolle '$roleText' ist erfolgreich aktiviert, aber der Operator hat nach Tokenversuch " +
                "$attempt von $maximumAttempts vor der nächsten Anmeldung abgebrochen."
            )
            throw (New-GovernanceRolePropagationException -Message $message -Session $Session -Claims $claims -RoleEntry $RoleEntry -Attempt $attempt -MaximumAttempts $maximumAttempts -Pending)
        }

        if ($decision -eq 'Wait') {
            Start-Sleep -Seconds $RolePropagationWaitSeconds
        }
    }

    # Verifiziertes Token in die Engine übernehmen und optionale Zusatzrollen auswerten.
    $entryTenantId = [string] (Get-SafeProperty -InputObject $result.Entry -Name 'TenantId')
    $storeKey = if ([string]::IsNullOrWhiteSpace($entryTenantId)) { $Session.TenantId } else { $entryTenantId }
    $Session.Engine.SetTokenForTenantAndScope($storeKey, $script:GraphDefaultScope, $result.Entry)
    $Session.Claims = $claims
    $Session.ExpectedAccount = [string] $claims.Account
    $Session.ExpectedObjectId = [string] $claims.ObjectId
    $Session.ExpectedHomeTenantId = [string] $claims.HomeTenantId
    $Session.ExpectedHomeTenantClaimPresent = [bool] (Get-SafeProperty -InputObject $claims -Name 'HomeTenantClaimPresent' -Default (
            -not [string]::IsNullOrWhiteSpace([string] $claims.HomeTenantId)
        ))
    $Session.ExpectedClientAppId = [string] $claims.ClientAppId
    Save-GovernanceAuthenticationContext -Session $Session

    Write-GovernanceTrace -Category TOKEN -Message "Das neue Token für '$fqdn' enthält die Rolle '$roleText' (Claim wids)."
    Write-Log -Symbol Done -Message "Angemeldet $accountText $($script:ConsoleDot) Tenant geprüft $($script:ConsoleDot) Rolle '$roleText' im Token"

    $missingAdditional = [System.Collections.Generic.List[object]]::new()

    foreach ($extra in $additional) {
        if ($claims.Wids -contains [string] $extra.RoleDefinitionId) {
            Write-GovernanceTrace -Category TOKEN -Message "Das neue Token für '$fqdn' enthält auch die Rolle zum Beenden '$($extra.RoleName)' (Claim wids)."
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
        MissingAdditional            = $missingAdditional.ToArray()
        RolePropagationAttempts      = $attempt
        MaximumRolePropagationAttempts = $maximumAttempts
    }
}

function Assert-SessionLifetime {
    <#
    .SYNOPSIS
    Prüft, dass sowohl Zugriffstoken als auch aktive Verzeichnisrolle noch mindestens für die geforderte Dauer gelten.

    .DESCRIPTION
    Diese Schutzfunktion verhindert in Master001 und Member-Tenants, dass mehrstufige Governance-Abläufe mit einem kurz
    vor dem Ablauf stehenden Token oder einer endenden PIM-Rolle begonnen werden. Sie vergleicht das Token-Ablaufdatum
    (Claim exp) mit RoleEndUtc (und optional TerminationRoleEndUtc), arbeitet rein im Arbeitsspeicher ohne
    Microsoft-Graph-Aufruf und bricht bei Unterschreitung von MinimumMinutes mit Nennung des begrenzenden Faktors ab.

    .PARAMETER Session
    Die zu prüfende Master- oder Member-Sitzung.

    .PARAMETER MinimumMinutes
    Erforderliche Mindestrestlaufzeit in Minuten (Standard: 15 Minuten; vor Phase-2-Schreibschritten 5 Minuten).

    .PARAMETER IncludeTerminationRole
    Bezieht zusätzlich TerminationRoleEndUtc in die Ermittlung des frühesten Ablaufzeitpunkts ein.

    .OUTPUTS
    PSCustomObject mit RemainingMinutes, LimitedBy (Token oder Rolle) und LimitUtc.

    .NOTES
    Bei delegierten Rollen (RoleDelegated) begrenzt mangels lokalem PIM-Enddatum ausschließlich das Token die Laufzeit.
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

    # Frühesten Ablaufzeitpunkt aus Token-Ende, primärer Rolle und optionaler Beendigungsrolle ermitteln.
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

    # Verbleibende Minuten berechnen und bei Unterschreitung des Schwellenwerts kontrolliert abbrechen.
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

# ---------------------------------------------------------------------------
# Gemeinsame Sitzungs-Dispatcher für fokussierte Operator-Skripte
# ---------------------------------------------------------------------------

function Get-GovernanceToolkitSessionContext {
    <#
    .SYNOPSIS
    Liefert den persistenten Kontext des gestarteten Governance-Toolkits, falls eine gültige Master-Sitzung besteht.

    .DESCRIPTION
    Diese rein lokale Kontextfunktion wird von fokussierten Operator-Skripten und dem End-to-End-Workflow aufgerufen,
    wenn sie aus Start-GovernanceToolkit.ps1 gestartet werden. Sie liest den globalen Sitzungskontext mit
    Master001-Sitzung, gemeinsamer AzureApiEngine, Konfiguration, Member-Liste und PIM-Dauer; sie nimmt keinerlei
    Microsoft-Graph-Aufruf vor und verändert keinen Tenant-Zustand. Bei einem Direktaufruf ohne Toolkit-Kontext liefert
    sie $null, sodass die bestehende eigenständige Authentifizierung unverändert erfolgt.

    .PARAMETER GoverningTenantFqdn
    Optionaler FQDN zur Prüfung, dass der gespeicherte Kontext denselben Master001-Tenant adressiert.

    .OUTPUTS
    PSCustomObject des aktiven Toolkit-Kontexts oder $null, wenn Start-GovernanceToolkit.ps1 keinen Kontext eröffnet hat.

    .NOTES
    Der globale Kontext enthält keine Tokens selbst; die Tokens verbleiben ausschließlich in AzureApiEngine und MasterSession.Claims.
    #>
    param(
        [string] $GoverningTenantFqdn = ''
    )

    # Globalen Kontext ohne StrictMode-Fehler abfragen und gegen den gewünschten Master001-FQDN absichern.
    $contextVariable = Get-Variable -Name GovernanceToolkitSessionContext -Scope Global -ErrorAction SilentlyContinue

    if ($null -eq $contextVariable) {
        return $null
    }

    $context = $contextVariable.Value

    if ($null -eq $context -or $null -eq (Get-SafeProperty -InputObject $context -Name 'MasterSession')) {
        return $null
    }

    if (-not [string]::IsNullOrWhiteSpace($GoverningTenantFqdn)) {
        $contextTenantFqdn = [string] $context.GoverningTenantFqdn
        $tenantMatches = [string]::Equals(
            $contextTenantFqdn,
            $GoverningTenantFqdn,
            [System.StringComparison]::OrdinalIgnoreCase
        )

        if (-not $tenantMatches) {
            return $null
        }
    }

    return $context
}

function Restore-GovernanceToolkitRuntimeState {
    <#
    .SYNOPSIS
    Stellt die laufbezogenen Rollen-IDs und Anmeldezähler aus einer bereits authentifizierten Toolkit-Sitzung wieder her.

    .DESCRIPTION
    Fokussierte Skripte werden über den Call-Operator gestartet und besitzen deshalb eigene $script:-Variablen. Diese
    rein lokale Funktion kopiert die im Startup aus Master001 ermittelten Rollen-IDs sowie die Anmeldezähler in den
    aktuellen Skriptbereich, damit GDAP-Tokenprüfungen und Zusammenfassungen den bestehenden Kontext verwenden. Sie
    nimmt keinen Microsoft-Graph-Aufruf vor, verändert keinen Tenant-Zustand und speichert keine Tokens.

    .PARAMETER SessionContext
    Der Kontext aus Get-GovernanceToolkitSessionContext.

    .OUTPUTS
    Kein Rückgabewert. Aktualisiert ausschließlich laufbezogene Skriptvariablen.

    .NOTES
    Muss vor der ersten Fachoperation eines fokussierten Skripts aufgerufen werden.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $SessionContext
    )

    # Rollen-IDs aus Master001 kopieren, nicht referenzieren, damit ein Unterlauf den Startup-Kontext nicht verändert.
    $restoredRoleIds = @{}
    $sourceRoleIds = Get-SafeProperty -InputObject $SessionContext -Name 'GovernanceRoleIds' -Default @{}

    foreach ($key in @($sourceRoleIds.Keys)) {
        $restoredRoleIds[$key] = $sourceRoleIds[$key]
    }

    $script:GovernanceRoleIds = $restoredRoleIds
    $script:ConsoleIndent = 0
    $script:BetaNoticeShown = $false
    $script:SignInTotals = @{
        Master = [int] (Get-SafeProperty -InputObject $SessionContext -Name 'MasterSignInCount' -Default 1)
        Member = 0
    }
    $script:DeclinedTerminations = @{}
    $script:PhasesRun = [System.Collections.Generic.List[string]]::new()
}

function Save-GovernanceToolkitRuntimeState {
    <#
    .SYNOPSIS
    Übernimmt zur Laufzeit neu ermittelte Master001-Rollen-IDs aus einem Menüschritt in den persistenten Toolkit-Kontext.

    .DESCRIPTION
    Diese rein lokale Synchronisierungsfunktion wird nach einer fokussierten oder End-to-End-Operation aufgerufen, die
    aus Start-GovernanceToolkit.ps1 gestartet wurde. Hat die Operation in Master001 zusätzliche Rollen-IDs aus
    Templates, Beziehungs-Snapshots oder PIM-Antworten gelernt, bleibt die Zuordnung damit für spätere GDAP-Prüfungen
    in einem anderen Menüschritt erhalten. Sie verändert keinen Tenant-Zustand, ruft Microsoft Graph nicht auf und
    speichert ausschließlich Rollen-IDs und den Master-Anmeldezähler, niemals Tokenwerte.

    .PARAMETER SessionContext
    Der persistente Toolkit-Kontext, der für die restliche Menü-Sitzung aktualisiert wird.

    .OUTPUTS
    Kein Rückgabewert. Aktualisiert GovernanceRoleIds und MasterSignInCount auf dem Sitzungs-Kontext.

    .NOTES
    Es wird eine neue Hashtable erzeugt, damit nachfolgende Skriptbereiche die gespeicherte Laufzuordnung nicht versehentlich teilen.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $SessionContext
    )

    $roleIds = @{}

    foreach ($key in @($script:GovernanceRoleIds.Keys)) {
        $roleIds[$key] = $script:GovernanceRoleIds[$key]
    }

    $SessionContext.GovernanceRoleIds = $roleIds
    $SessionContext.MasterSignInCount = [int] (Get-SafeProperty -InputObject $SessionContext.MasterSession -Name 'SignInCount' -Default $SessionContext.MasterSignInCount)
}

function Invoke-MasterGovernanceOperation {
    <#
    .SYNOPSIS
    Initialisiert die AzureApiEngine, meldet an Master001 an, bereitet die Rolle vor und führt eine Fachoperation aus.

    .DESCRIPTION
    Dieser gemeinsame Ausführungsrahmen stellt sicher, dass alle fokussierten Discovery- und Reconciliation-Skripte
    (Get-GovernanceTemplate.ps1, Get-GovernanceRelationship.ps1, Compare-GovernanceRelationship.ps1,
    New-GovernanceRelationshipRequest.ps1, Approve-GovernanceRelationshipRequest.ps1,
    Find-GovernanceRelationshipCandidate.ps1, Remove-GovernanceRelationshipCandidate.ps1,
    Find-GovernanceTenantOnboardingCandidate.ps1 und Invoke-GovernanceTenantOnboarding.ps1) exakt dieselbe Engine-Initialisierung,
    Tenant-Auflösung, Browser-Anmeldung und PIM-Rollenvorbereitung an Master001 nutzen wie der Gesamtlauf. Die Funktion
    importiert das Engine-Modul. Bei einem Aufruf aus Start-GovernanceToolkit.ps1 verwendet er die bereits
    authentifizierte Master001-Sitzung wieder, ohne zweite Anmeldung und ohne Stoppen der gemeinsamen Engine. Beim
    direkten Skriptaufruf löst er die Master001-Tenant-ID auf, startet die Engine, meldet an und stoppt sie im
    finally-Block wie bisher.

    .PARAMETER GoverningTenantFqdn
    Der primäre Domänenname (FQDN) oder die Tenant-GUID des Master001-Tenants.

    .PARAMETER EngineModulePath
    Pfad zum bereitgestellten Modulordner der AzureApiEngine.

    .PARAMETER OperationTitle
    Fachlicher Titel der Operation für das Einleitungsprotokoll.

    .PARAMETER Operation
    Skriptblock, der innerhalb der aktiven Master001-Sitzung ausgeführt wird und MasterSession sowie Engine erhält.

    .PARAMETER AccessCapability
    Fachliche Zugriffskategorie der direkten Master-Rollenvorbereitung. TemplateManagement und RelationshipRead verwenden
    jeweils den eng gefassten Inventar-Scope-Satz; bestehende Toolkit-Sitzungen behalten ihre bereits validierte gemeinsame
    Scope-Union.

    .PARAMETER RoleActivationDurationMinutes
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 120 Minuten akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.
    .PARAMETER RoleActivationJustification
    Begründung für eine eventuell erforderliche PIM-Selbstaktivierung.

    .PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für die PIM-Aktivierung.

    .PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für die PIM-Aktivierung.

    .PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung einer per PIM aktivierten Rolle mit weniger als 15 Minuten Restlaufzeit.

    .PARAMETER TimeoutMinutes
    Zeitlimit in Minuten für Propagations- und Aktivierungswartezeiten (1 bis 240).

    .OUTPUTS
    System.Object. Das unveränderte Rückgabeergebnis des übergebenen Fach-Skriptblocks.

    .NOTES
    Unter -WhatIf kehrt die Funktion mit einer klaren Meldung und leerem Ergebnis zurück, falls die Master-Rolle erst aktiviert werden müsste.
    #>
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $GoverningTenantFqdn,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $EngineModulePath,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $OperationTitle,

        [Parameter(Mandatory)]
        [scriptblock] $Operation,

        [ValidateSet('GeneralGovernanceRead', 'TemplateManagement', 'RelationshipRead', 'ComparisonRead', 'MaintenanceUpdate')]
        [string] $AccessCapability = 'GeneralGovernanceRead',

        [ValidateRange(120, 120)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole,

        [ValidateRange(1, 240)]
        [int] $TimeoutMinutes = 10
    )

    # Tenant-Bezeichner vor dem Laden der Engine validieren und Laufzustand zurücksetzen.
    if (-not (Test-TenantIdentifier -Value $GoverningTenantFqdn)) {
        throw "Ungültiger Tenant-Bezeichner '$GoverningTenantFqdn'; erwartet wird ein FQDN oder eine Tenant-GUID."
    }

    $toolkitContext = Get-GovernanceToolkitSessionContext -GoverningTenantFqdn $GoverningTenantFqdn

    if ($null -ne $toolkitContext) {
        # Der fokussierte Skriptbereich besitzt eigene Module- und Rollenvariablen; nur die Bindung, nicht die Engine,
        # wird neu registriert. Master-Anmeldung und PIM-Rollenbereitstellung bleiben beim Startup-Kontext.
        Import-GovernanceEngine -Path $EngineModulePath
        Restore-GovernanceToolkitRuntimeState -SessionContext $toolkitContext
        $masterSession = $toolkitContext.MasterSession
        $engine = $toolkitContext.Engine
        $timeoutSeconds = $TimeoutMinutes * 60

        if (-not [bool] (Get-SafeProperty -InputObject $masterSession -Name 'RoleReady' -Default $false)) {
            throw "Die gespeicherte Master-Sitzung für '$GoverningTenantFqdn' besitzt keine verifizierte aktive Rolle."
        }

        Write-Phase -Title 'MASTER'

        try {
            return (
                Use-GovernanceSession -Session $masterSession -ScriptBlock {
                    & $Operation $masterSession $engine $timeoutSeconds
                }
            )
        }
        finally {
            Save-GovernanceToolkitRuntimeState -SessionContext $toolkitContext
        }
    }

    Reset-GovernanceRunState
    Import-GovernanceEngine -Path $EngineModulePath

    Write-Phase -Title 'VORBEREITUNG'
    Write-Log -Symbol Info -Message "${OperationTitle}: Master $GoverningTenantFqdn."

    $masterTenantId = Resolve-GovernanceTenantId -Tenant $GoverningTenantFqdn

    if (-not $masterTenantId) {
        throw (
            "Die Tenant-ID des Masters '$GoverningTenantFqdn' konnte nicht ermittelt werden " +
            '(FQDN prüfen oder login.microsoftonline.com nicht erreichbar).'
        )
    }

    Write-Log -Symbol Info -Message "Master ${GoverningTenantFqdn}: Tenant-ID $masterTenantId."

    # Engine starten, Master001-Sitzung anmelden, Rolle vorbereiten und im finally-Block immer stoppen.
    $timeoutSeconds = $TimeoutMinutes * 60
    $engine = $null
    $requiredMasterScopes = switch ($AccessCapability) {
        'TemplateManagement' { $script:TemplateMasterRequiredScopes }
        'RelationshipRead' { $script:RelationshipReadMasterRequiredScopes }
        'ComparisonRead' { $script:ComparisonReadMasterRequiredScopes }
        'MaintenanceUpdate' { $script:MaintenanceUpdateMasterRequiredScopes }
        default { $script:MasterRequiredScopes }
    }

    try {
        $engine = New-GovernanceEngine
        Write-Log -Symbol Done -Message 'AzureApiEngine gestartet (eine Engine für alle Tenants; Tokens nur im Arbeitsspeicher).'

        $masterSession = New-GovernanceSession -Kind 'Master' -Engine $engine -TenantFqdn $GoverningTenantFqdn -TenantId $masterTenantId -RequiredScopes $requiredMasterScopes
        $roleParameters = @{
            Session                  = $masterSession
            Justification            = $RoleActivationJustification
            TicketNumber             = $RoleActivationTicketNumber
            TicketSystem             = $RoleActivationTicketSystem
            RenewExpiringRole        = [bool] $RenewExpiringRole
            ActivationTimeoutSeconds = [Math]::Min(120, $timeoutSeconds)
            AccessCapability         = $AccessCapability
        }

        Write-Phase -Title 'MASTER'

        return (
            Use-GovernanceSession -Session $masterSession -ScriptBlock {
                $null = Connect-GovernanceTenant -Session $masterSession
                $null = Initialize-GovernanceRole @roleParameters

                if ($masterSession.RoleSkippedByWhatIf) {
                    Write-Log -Message (
                        "WhatIf: Die Rolle '$($masterSession.RoleName)' im Master $($masterSession.RolePlan). " +
                        'Ohne aktive Rolle sind Abfragen im Master nicht verlässlich möglich.'
                    )
                    return
                }

                & $Operation $masterSession $engine $timeoutSeconds
            }
        )
    }
    finally {
        Stop-GovernanceEngine -Engine $engine
    }
}

function Invoke-MemberGovernanceOperation {
    <#
    .SYNOPSIS
    Öffnet ausgehend von einer aktiven Master001-Sitzung die Member-Sitzung, bereitet die Rolle vor und führt den Fachblock aus.

    .DESCRIPTION
    Dieser Ausführungsrahmen wird von fokussierten Operator-Skripten genutzt, die sowohl Master001 als auch einen
    Member-Tenant benötigen     (Approve-GovernanceRelationshipRequest.ps1, Remove-GovernanceRelationshipCandidate.ps1 und
    Invoke-GovernanceTenantOnboarding.ps1). Er prüft
    die Restlaufzeit des Master001-Tokens, löst und validiert die Member-Tenant-ID (Get-MemberPreflightError), erstellt
    die Member-Sitzung mit optionalem Beendigungs-Scope, meldet interaktiv am Member an, stellt die Rolle per PIM oder
    GDAP-Delegation bereit und führt den übergebenen Skriptblock innerhalb von Use-GovernanceSession für den Member aus.

    .PARAMETER MasterSession
    Die bereits angemeldete und rollenbereite Master001-Sitzung.

    .PARAMETER Engine
    Die gemeinsame AzureApiEngine-Instanz des Laufs.

    .PARAMETER GovernedTenantFqdn
    Der primäre Domänenname (FQDN) oder die Tenant-GUID des Ziel-Members.

    .PARAMETER Operation
    Skriptblock, der innerhalb der aktiven Member-Sitzung ausgeführt wird und MemberSession erhält.

    .PARAMETER AccessCapability
    Explizite fachliche Zugriffskategorie für die primäre Member-Rolle. Request-Annahme und Beziehungsbeendigung dürfen
    keine gemeinsame Einladungs- oder Beziehungsprobe erben. RelationshipManagement (sichtbare Option [6]) verlangt
    ausschließlich TenantGovernance-Relationship.ReadWrite.All plus PIM-/Benutzer-Scopes, führt keine Settings-,
    Einladungs- oder Request-Probe aus und aktiviert bei der Anmeldung keine Rolle: Die Beendigungsrolle (Tenant
    Governance Relationship Administrator, ersatzweise Global Administrator) wird erst nach der ersten gültigen
    Einzelbestätigung über Resolve-TerminationPrerequisite und Complete-TerminationRole bereitgestellt.

    .PARAMETER RoleActivationDurationMinutes
    Veralteter Kompatibilitätsparameter. Bei expliziter Übergabe wird ausschließlich 120 Minuten akzeptiert;
    die PIM-Aktivierung verwendet immer den zentralen Atruvia-Standard von genau zwei Stunden.
    .PARAMETER RoleActivationJustification
    Begründung für eine eventuell erforderliche PIM-Selbstaktivierung im Member.

    .PARAMETER RoleActivationTicketNumber
    Optionale Ticketnummer für die PIM-Aktivierung im Member.

    .PARAMETER RoleActivationTicketSystem
    Optionales Ticketsystem für die PIM-Aktivierung im Member.

    .PARAMETER RenewExpiringRole
    Erlaubt die Erneuerung einer bald ablaufenden PIM-Rolle im Member.

    .PARAMETER TimeoutSeconds
    Zeitlimit in Sekunden für Rollenaktivierungen und Propagationsprüfungen.

    .OUTPUTS
    System.Object. Das Rückgabeergebnis des Member-Skriptblocks.

    .NOTES
    Verhindert technisch über ForbiddenTenantId, dass sich der Operator im Browser versehentlich erneut an Master001 anmeldet.
    #>
    param(
        [Parameter(Mandatory)]
        [object] $MasterSession,

        [Parameter(Mandatory)]
        [object] $Engine,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string] $GovernedTenantFqdn,

        [Parameter(Mandatory)]
        [scriptblock] $Operation,

        [ValidateSet('RequestAcceptance', 'MaintenanceRequestAcceptance', 'RelationshipManagement', 'InvitationManagement', 'GeneralGovernanceRead', 'TokenValidationOnly')]
        [string] $AccessCapability = 'GeneralGovernanceRead',

        [ValidateRange(120, 120)]
        [int] $RoleActivationDurationMinutes,

        [ValidateNotNullOrEmpty()]
        [string] $RoleActivationJustification = $script:DefaultActivationJustification,

        [string] $RoleActivationTicketNumber = '',

        [string] $RoleActivationTicketSystem = '',

        [switch] $RenewExpiringRole,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    # Bezeichner, Master-Restlaufzeit und Member-Tenant-ID vor der Anmeldung prüfen.
    if (-not (Test-TenantIdentifier -Value $GovernedTenantFqdn)) {
        throw "Ungültiger Tenant-Bezeichner '$GovernedTenantFqdn'; erwartet wird ein FQDN oder eine Tenant-GUID."
    }

    $null = Assert-SessionLifetime -Session $MasterSession
    $memberTenantId = [string] (Resolve-GovernanceTenantId -Tenant $GovernedTenantFqdn)
    $preflightError = Get-MemberPreflightError -MemberFqdn $GovernedTenantFqdn -MemberTenantId $memberTenantId -MasterTenantId $MasterSession.TenantId

    if ($preflightError) {
        throw $preflightError
    }

    # Member-Sitzung anlegen, im Member-Kontext anmelden, Rolle bereitstellen und Fachblock ausführen.
    $memberRequiredScopes = switch ($AccessCapability) {
        'MaintenanceRequestAcceptance' { $script:MaintenanceRequestAcceptanceRequiredScopes }
        'RelationshipManagement' { $script:RelationshipManagementMemberRequiredScopes }
        default { $script:MemberRequiredScopes }
    }
    $memberOptionalScopes = if ($AccessCapability -in @('MaintenanceRequestAcceptance', 'RelationshipManagement')) {
        @()
    }
    else {
        $script:MemberOptionalScopes
    }
    $sessionParameters = @{
        Kind              = 'Member'
        Engine            = $Engine
        TenantFqdn        = $GovernedTenantFqdn
        TenantId          = $memberTenantId
        RequiredScopes    = $memberRequiredScopes
        OptionalScopes    = $memberOptionalScopes
        ForbiddenTenantId = $MasterSession.TenantId
    }
    $memberSession = New-GovernanceSession @sessionParameters

    $roleParameters = @{
        Session                  = $memberSession
        AccessCapability         = $AccessCapability
        Justification            = $RoleActivationJustification
        TicketNumber             = $RoleActivationTicketNumber
        TicketSystem             = $RoleActivationTicketSystem
        RenewExpiringRole        = [bool] $RenewExpiringRole
        ActivationTimeoutSeconds = [Math]::Min(120, $TimeoutSeconds)
    }

    $phaseTitle = if ($AccessCapability -eq 'RelationshipManagement') {
        "MEMBER-AUTHENTIFIZIERUNG $($script:ConsoleDot) $GovernedTenantFqdn"
    }
    else {
        "MEMBER $($script:ConsoleDot) $GovernedTenantFqdn"
    }
    Write-Phase -Title $phaseTitle -Kind Member

    return (
        Use-GovernanceSession -Session $memberSession -ScriptBlock {
            $null = Connect-GovernanceTenant -Session $memberSession

            # Option [6] stellt bei der Anmeldung bewusst keine Rolle bereit; die Beendigungsrolle folgt erst nach der
            # ersten gültigen Einzelbestätigung. Hier werden nur Kontoart (lokal oder delegiert) und Restlaufzeit geprüft.
            if ($AccessCapability -eq 'RelationshipManagement') {
                $null = Initialize-RelationshipManagementSession -Session $memberSession
                & $Operation $memberSession
                return
            }

            $null = Initialize-GovernanceRole @roleParameters

            if ($memberSession.RoleSkippedByWhatIf) {
                Write-Log -Message "WhatIf: Die Rolle '$($memberSession.RoleName)' im Member $($memberSession.RolePlan)."
                return
            }

            & $Operation $memberSession
        }
    )
}

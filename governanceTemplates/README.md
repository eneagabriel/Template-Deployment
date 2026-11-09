# Governance Templates

## Handshakes

Governance Handshakes werden auf Basis der Konfiguration in JSON erstellt. Die Konfiguration ist der Single-Point-Of-Truth, welche Governance Beziehungen bestehen. 

Existierende Beziehungen die nicht im JSON erfasst sind müssen gelöscht werden (inkl. Logging & Warnung).

```json
{
    "iamStage": "Entwicklung",
    "governanceTenantPrimaryDomain": "",
    "governanceTenantId": "",
    "governedTenants": [
        {
            "tenantPrimaryDomain": "",
            "tenantId": "",
            "handshakeStatusGovernanceTenant": "",
            "handshakeStatusTenant":""

        },
        {
            "tenantPrimaryDomain": "",
            "tenantId": "",
            "handshakeStatusGovernanceTenant": "",
            "handshakeStatusTenant":""
        }
    ]
}
```
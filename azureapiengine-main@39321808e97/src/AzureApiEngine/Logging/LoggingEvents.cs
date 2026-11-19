using System;

namespace AzureApiEngine.Logging;

/// <summary>
/// Generisches Log-Event der AzureApiEngine.
/// Wird z.B. vom <see cref="QueueAzureApiObserver"/> in eine BlockingCollection
/// geschrieben und kann in PowerShell oder anderen Hosts ausgewertet werden.
/// </summary>
public sealed record AzureApiLogEvent(
    DateTimeOffset   Timestamp,
    AzureApiLogLevel Level,
    AzureApiLogEventKind Kind,
    string           Message,
    string?          RequestId = null,
    Exception?       Exception = null,
    string?          SubSource = null,
    string?          TenantId  = null);
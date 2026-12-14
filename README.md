# Neptone

## Server address

Use the single API address provided during enrollment. All requests, including
playback and downloads, use that endpoint. NeptoneD handles media pool selection
internally. Changing the replica count requires no device configuration.

The transport offers an ALPN hint for audiobook, music and podcast requests
and keeps their connections separate. The server still negotiates HTTP/1.1
and validates the enrolled device directly. A standalone server or one
without a dedicated pool serves those requests on the general API.

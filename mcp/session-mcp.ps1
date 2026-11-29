param(
    [string]$Config,
    [string]$OriginSessionId,
    [string]$OriginDirectory
)

# A caller-supplied pair is not native identity. This retired entrypoint fails
# closed instead of carrying machine-specific routes in a portable package.
throw 'The legacy session MCP entrypoint is retired. Configure the OpenCode native source adapter and its operator-owned profile; see docs/MCP.md. No message was sent.'

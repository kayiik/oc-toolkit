# Your first coordination task

John has an implementation session and wants a second opinion without copying
messages between terminals. He installs the toolkit, connects it to his
OpenCode runtime, and asks the sessions to exchange a result.

That is the starting point. A dedicated coordinator, managed assignments, Codex,
dot, and background supervision are optional.

## 1. Install the bundle

Download or clone the repository. In its directory, use PowerShell 7 to preview
and install into an existing project:

```powershell
pwsh -NoProfile -File .\install.ps1 -Scope Project -Target "C:\work\app" -Preview
pwsh -NoProfile -File .\install.ps1 -Scope Project -Target "C:\work\app"
```

Replace `C:\work\app` with your project. Reopen OpenCode in that project so it
loads the installed skills and command. The runtime is
`C:\work\app\.coordination-toolkit`.

For one installation across projects, use `-Scope User` instead of the
`-Scope Project -Target ...` arguments. See [installation and updates](OPERATOR-GUIDE.md).

## 2. Select your runtime

Use an authenticated OpenCode v2 API and the actual project directory. If your
OpenCode service is already running, reuse it. Otherwise configure a service
through OpenCode. Set up the credential environment reference in the processes
that need it; do not paste its value into a prompt or a committed file.

[Runtime configuration](RUNTIME.md) explains this normal connection setup.
The toolkit does not require a particular model or provider.

## 3. Give the current session a small task

Start with explanation and review, not concurrent edits:

> Use coordinate-work. In this repository, have an implementation participant
> read README.md and explain what the project does. Have a second participant
> independently check that explanation against the file. Reuse appropriate
> sessions or create participants within the scope I approve. Exchange the
> results through the relay and give me the reviewed conclusion. Make no edits.

You can also enter `/coordinate` followed by the task.

The session should identify concrete participants, pass context and a reply
address, inspect the returned work, and report what was checked. The host runs
the model turns; the toolkit provides the coordination guidance and transport.
The same participants can talk directly without making one a permanent manager.

## 4. Inspect a first message yourself

The CLI is available when you want to inspect routing or perform the exchange
manually. These commands assume a Project install and an already configured
credential environment:

```powershell
$project = 'C:\work\app'
$server = 'http://127.0.0.1:4096'
$relay = Join-Path $project '.coordination-toolkit/relay.ps1'
$state = Join-Path $env:LOCALAPPDATA 'coordination-toolkit/first-task'

& $relay help
& $relay discover -Tool opencode -Server $server -Directory $project
```

The directory and port are examples. Use the endpoint from your own runtime.
`discover` lists native sessions; it does not choose or announce one for you.
Open two sessions in the project if you do not already have suitable ones.
Select their actual IDs from native metadata:

```powershell
$planningSession = '<actual-planning-session-id>'
$implementationSession = '<actual-implementation-session-id>'

& $relay announce -StateHome $state -Tool opencode -Label planning `
  -Session $planningSession -Server $server -Directory $project
& $relay announce -StateHome $state -Tool opencode -Label implementation `
  -Session $implementationSession -Server $server -Directory $project

& $relay list -StateHome $state
```

Labels are convenient addresses, not permissions or permanent roles.

Generate an ID once, retain it, and send:

```powershell
$requestId = [guid]::NewGuid().ToString('N')
& $relay send -StateHome $state -To implementation -From planning `
  -MessageId $requestId `
  -Text 'Read README.md. Reply through the relay with a one-sentence summary. Make no edits.'

& $relay reconcile -StateHome $state -MessageId $requestId
```

The default active delivery can start a model turn. The recipient uses the
incoming message's ID and return address to reply. With shared state, the
equivalent reply command is:

```powershell
& $relay reply -StateHome $state -InReplyTo $requestId -From implementation `
  -MessageId "$requestId-reply" -Text '<the reviewed summary>'

& $relay read -StateHome $state -To planning -Limit 10
```

You can run that reply yourself to check return routing; that is a human-driven
transport check, not evidence of an autonomous agent result. For an agent task,
inspect the actual participant's returned work. If it only answered in its own
terminal, ask it to send through the carried relay reply address.

Success means the intended receiver got the request and the intended sender
received its correlated reply. An accepted receipt by itself is not completion.
After uncertainty, reconcile the same request ID rather than generating another.

## 5. Move on to useful work

Give participants distinct edit areas, explain dependencies, and require evidence
appropriate to the task. Keep a short shared note for work spanning sessions.

- [Communication commands](COMMUNICATION.md): direct addresses, replies, context delivery, and observation.
- [Coordination practices](PROTOCOL.md): planning, delegation, review, and handoff.
- [Supported integrations](SUPPORT.md): choose an adapter for the operation you need.
- [Operator guide](OPERATOR-GUIDE.md): updates, repair, and uninstall.

Ordinary sends do not start a watcher. Use finite follow-up or the managed
workflow only when the task benefits from them.

import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const directory = process.argv[2];
const token = `synthetic-team-${crypto.randomBytes(20).toString('hex')}`;
const conversations = new Map();
const submissions = new Map();
const requests = [];
let mode = '', sends = 0, redirects = 0;
const server = http.createServer(async (req, res) => {
  const json = (status, value) => {
    res.writeHead(status, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(value));
  };
  let bytes = '';
  for await (const chunk of req) bytes += chunk;
  const body = bytes ? JSON.parse(bytes) : {};
  if (req.url === '/test/report') return json(200, { sends, redirects, requests });
  if (req.url === '/test/mode') { mode = body.mode; return json(200, {}); }
  if (req.url === '/test/seed') {
    conversations.set(body.taskId, body.messages);
    return json(200, {});
  }
  if (req.url === '/test/stop') { json(200, {}); return server.close(); }
  if (req.url === '/redirected') { redirects++; return json(200, {}); }
  if (req.headers.authorization !== `Bearer ${token}`) return json(401, {});
  requests.push({ method: req.method, path: req.url, body });
  if (req.url === '/v1/identity') return json(200, { serverId: mode === 'identity' ? 'another-server' : 'server-one' });
  if (req.url === '/v1/agent-tasks/list') return json(200, {
    agentId: body.agentId,
    tasks: body.agentId === 'agent-one' ? ['one', 'two'].map(n => ({
      id: `task-${n}`, agentId: 'agent-one', threadId: `thread-${n}`, state: 'idle', activeTurnId: null,
    })) : [],
    limit: 2,
  });
  if (req.url === '/v1/agent-tasks/read') return json(200, {
    agentId: body.agentId,
    threadId: mode === 'read-binding' ? 'another-thread' : body.taskId.replace('task-', 'thread-'),
    activeTurnId: null, revision: 1, messages: conversations.get(body.taskId) ?? [],
  });
  if (req.url !== '/v1/agent-tasks/send') return json(404, {});
  sends++;
  if (mode === 'redirect') {
    res.writeHead(302, { Location: '/redirected' });
    return res.end();
  }
  if (mode === 'rejected') return json(403, { secret: token });
  if (!body.clientMessageId || !body.text || body.agentId !== 'agent-one' ||
      !['task-one', 'task-two'].includes(body.taskId)) return json(400, {});
  const key = `${body.agentId}/${body.taskId}/${body.clientMessageId}`;
  if (!submissions.has(key)) {
    const id = `native-${submissions.size + 1}`;
    submissions.set(key, {
      messageId: id, deliveries: [{
        id: `delivery-${id}`, recipientAgentId: mode === 'recipient' ? 'another-agent' : body.agentId,
        status: 'queued', position: 1,
      }],
    });
    const messages = conversations.get(body.taskId) ?? [];
    messages.push({ id: submissions.get(key).deliveries[0].id, author: 'user', itemType: 'message', text: body.text, clientMessageId: body.clientMessageId });
    conversations.set(body.taskId, messages);
  }
  if (mode === 'drop') return req.socket.destroy();
  return json(202, submissions.get(key));
});
server.listen(0, '127.0.0.1', () => {
  fs.mkdirSync(directory, { recursive: true });
  const url = `http://127.0.0.1:${server.address().port}`;
  fs.writeFileSync(path.join(directory, 'url'), url);
  fs.writeFileSync(path.join(directory, 'token'), token, { mode: 0o600 });
  console.log(JSON.stringify({ url }));
});

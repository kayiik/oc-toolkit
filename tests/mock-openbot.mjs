// Synthetic Local scripts contract only; never starts OpenBot or a model.
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const directory = process.argv[2];
if (!directory || !path.isAbsolute(directory)) throw new Error('An isolated fixture directory is required.');
const token = crypto.randomBytes(32).toString('hex');
const requests = [], messages = new Map();
let posts = 0, redirected = 0;
const agents = ['agent-one', 'agent-uncertain', 'agent-redirect', 'agent-wrong', 'agent-large', 'agent-rejected'];
const server = http.createServer(async (request, response) => {
  const url = new URL(request.url, 'http://fixture.invalid');
  const json = (status, value) => {
    response.writeHead(status, { 'content-type': 'application/json' });
    response.end(JSON.stringify(value));
  };
  if (url.pathname === '/test/report') return json(200, { posts, redirected, requests });
  if (url.pathname === '/test/stop') {
    json(200, { stopped: true });
    server.close();
    return;
  }
  if (url.pathname === '/test/redirected') { redirected++; return json(200, {}); }
  if (request.headers.authorization !== `Bearer ${token}`) return json(401, { error: 'fixture authentication failed' });
  if (request.method === 'GET' && url.pathname === '/v1/agents') {
    return json(200, agents.map(id => ({ id, name: 'Same display name', routines: [] })));
  }
  const match = /^\/v1\/agents\/([^/]+)\/(messages|deliveries\/([^/]+))$/.exec(url.pathname);
  if (!match || !agents.includes(match[1])) return json(404, {});
  const [, agent, operation, deliveryId] = match;
  if (request.method === 'GET' && deliveryId) {
    if (deliveryId === 'delivery-mismatch') return json(200, { id: 'another-delivery', status: 'completed' });
    return json(200, { id: deliveryId, status: 'completed', turnId: 'fixture-turn', error: null, answer: 'Synthetic fixture answer, not model completion.' });
  }
  if (request.method !== 'POST' || operation !== 'messages') return json(405, {});
  let text = '';
  for await (const chunk of request) {
    text += chunk;
    if (text.length > 300000) { request.destroy(); return; }
  }
  const body = JSON.parse(text);
  posts++;
  requests.push({ method: request.method, path: url.pathname, body, authenticated: true });
  if (agent === 'agent-uncertain') { request.socket.destroy(); return; }
  if (agent === 'agent-redirect') {
    response.writeHead(307, { location: '/test/redirected' }); response.end(); return;
  }
  if (agent === 'agent-large') return json(202, { padding: 'x'.repeat(1100000) });
  if (agent === 'agent-rejected') return json(403, { error: `Never disclose service error bodies, even ${token}` });
  const key = `${agent}:${body.clientMessageId}`;
  if (!messages.has(key)) messages.set(key, {
    messageId: `message-${messages.size + 1}`,
    deliveries: [{ id: `delivery-${messages.size + 1}`, recipientAgentId: agent === 'agent-wrong' ? 'another-agent' : agent, status: 'queued', position: 1 }],
  });
  return json(202, messages.get(key));
});
server.listen(0, '127.0.0.1', () => {
  const url = `http://127.0.0.1:${server.address().port}`;
  fs.mkdirSync(directory, { recursive: true });
  fs.writeFileSync(path.join(directory, 'url'), url);
  fs.writeFileSync(path.join(directory, 'token'), token, { mode: 0o600 });
  console.log(JSON.stringify({ url }));
});

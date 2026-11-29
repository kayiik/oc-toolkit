// Isolated harness only: exercise the unmodified packaged client's native-context path.
import { pathToFileURL } from 'node:url';

const [clientPath, sessionID, directory, name, argsJSON] = process.argv.slice(2);
if (!clientPath || !sessionID || !directory || !name || !argsJSON) throw new Error('Expected isolated client path, native route, tool and JSON arguments.');
const { callSourceTool } = await import(pathToFileURL(clientPath).href);
const result = await callSourceTool({ name, args: JSON.parse(argsJSON), context: { sessionID, directory } });
console.log(JSON.stringify(result));

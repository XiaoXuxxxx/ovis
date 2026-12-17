const assert = require('node:assert/strict');
const { webcrypto } = require('node:crypto');
const fs = require('node:fs');
const vm = require('node:vm');

const source = fs.readFileSync(`${__dirname}/Sources/OvisSpeech/Resources/typhoon-speech.js`, 'utf8');
function page() {
  const messages = [], results = [], listeners = new Map();
  const window = {
    webkit: { messageHandlers: { typhoon: { postMessage: message => messages.push(message) } } },
    __stt: { models: [{ id: 'typhoon', engine: 'sherpa', langs: ['th'], menu: [{ lang: 'th-TH' }], badge: 'TH' }] },
  };
  vm.runInNewContext(source, {
    window, crypto: webcrypto, navigator: { language: 'th-TH' }, localStorage: { getItem: () => null },
    document: { documentElement: { lang: 'th-TH' }, head: { appendChild() {} }, createElement: () => ({}) },
    addEventListener: (name, listener) => listeners.set(name, listener),
  });
  const speech = new window.SpeechRecognition();
  speech.onresult = event => results.push(event.results[0][0].transcript);
  speech.start();
  return { window, messages, results, listeners };
}
const original = page(), replacement = page();
const [oldTake] = original.messages, [newTake] = replacement.messages;
assert.equal(oldTake.id, newTake.id);
replacement.window.__typhoon(oldTake.document, oldTake.id, 'result', 'old draft');
assert.deepEqual(replacement.results, []);
replacement.window.__typhoon(newTake.document, newTake.id, 'result', 'new draft');
assert.deepEqual(replacement.results, ['new draft']);
original.listeners.get('pagehide')();
assert.equal(original.messages[1].cmd, 'abort');
assert.equal(original.messages[1].document, oldTake.document);
console.log('Dictation check passed');

import {readFileSync} from 'node:fs';
import {resolve} from 'node:path';

const bridge=readFileSync(resolve(__dirname,'../native-app/LavaAppBridge.swift'),'utf8');
test('native file selection is awaited before the restore visit begins',()=>{
  expect(bridge).toContain('try await model.backup.chooseFile()');
  expect(bridge).toContain('guard flow == nil, canReadPresentation(.appSettings)');
  expect(bridge).not.toContain('model.account.');
});

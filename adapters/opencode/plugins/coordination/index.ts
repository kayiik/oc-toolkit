import { Plugin } from '@opencode/plugin';
import { registerSharedMessageV2 } from '../../shared-message-v2.mjs';

export default Plugin.define({
  id: 'coordination-source',
  async setup(ctx) {
    await registerSharedMessageV2(ctx);
  },
});

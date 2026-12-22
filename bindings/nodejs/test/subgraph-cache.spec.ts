import { ZenEngine } from '../index';
import { describe, expect, it } from '@jest/globals';

const subGraph = {
  nodes: [
    { id: 'in', name: 'in', type: 'inputNode', content: {} },
    { id: 'c', name: 'c', type: 'customNode', content: { kind: 'UDF', config: {} } },
    { id: 'out', name: 'out', type: 'outputNode', content: {} },
  ],
  edges: [
    { id: 'e1', sourceId: 'in', targetId: 'c' },
    { id: 'e2', sourceId: 'c', targetId: 'out' },
  ],
};

const topGraph = {
  nodes: [
    { id: 'in', name: 'in', type: 'inputNode', content: {} },
    { id: 'call', name: 'call', type: 'decisionNode', content: { key: 'sub.json' } },
    { id: 'out', name: 'out', type: 'outputNode', content: {} },
  ],
  edges: [
    { id: 'e1', sourceId: 'in', targetId: 'call' },
    { id: 'e2', sourceId: 'call', targetId: 'out' },
  ],
};

describe('Sub-graph content caching', () => {
  it('loads each decision once through the loader and reuses it across evaluations', async () => {
    const calls: string[] = [];
    const engine = new ZenEngine({
      loader: async (key: string) => {
        calls.push(key);
        return Buffer.from(JSON.stringify(key === 'sub.json' ? subGraph : topGraph));
      },
      customHandler: async () => ({ output: { ok: true } }),
    });

    const r1 = await engine.evaluate('top.json', {});
    const r2 = await engine.evaluate('top.json', {});

    // 两次求值结果一致
    expect(r1.result).toEqual({ ok: true });
    expect(r2.result).toEqual({ ok: true });
    // 动态 loader 只在首次被命中：top + sub 各一次，第二次求值零穿透
    expect(calls.sort()).toEqual(['sub.json', 'top.json']);
  }, 10000);
});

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

  it('loaderTtlMs=0 penetrates the loader on every evaluation', async () => {
    let calls = 0;
    const engine = new ZenEngine({
      // 按 key 分流：子图必须是叶子图，否则自引用递归会在 TTL=0 下无限穿透
      loaderTtlMs: 0,
      loader: async (key: string) => {
        calls += 1;
        return Buffer.from(JSON.stringify(key === 'sub.json' ? subGraph : topGraph));
      },
      customHandler: async () => ({ output: { ok: true } }),
    });

    await engine.evaluate('top.json', {});
    await engine.evaluate('top.json', {});
    // calls 是数字计数器（每次求值穿透 top + sub 各一次）
    expect(calls).toBe(4);
  }, 10000);

  it('invalidateDecision forces reload on next evaluation', async () => {
    const calls: string[] = [];
    const engine = new ZenEngine({
      loader: async (key: string) => {
        calls.push(key);
        return Buffer.from(JSON.stringify(key === 'sub.json' ? subGraph : topGraph));
      },
      customHandler: async () => ({ output: { ok: true } }),
    });

    await engine.evaluate('top.json', {});
    expect(calls.sort()).toEqual(['sub.json', 'top.json']);

    // 返回清除的条目数：恰好 1（只失效 top.json；sub.json 仍命中缓存）
    expect(engine.invalidateDecision('top.json')).toBe(1);
    await engine.evaluate('top.json', {});
    expect(calls.sort()).toEqual(['sub.json', 'top.json', 'top.json']);
  }, 10000);

  it('refreshDecision eagerly reloads the graph with decision-children cascade', async () => {
    const calls: string[] = [];
    const engine = new ZenEngine({
      loader: async (key: string) => {
        calls.push(key);
        return Buffer.from(JSON.stringify(key === 'sub.json' ? subGraph : topGraph));
      },
      customHandler: async () => ({ output: { ok: true } }),
    });

    await engine.refreshDecision('top.json');
    expect(calls.sort()).toEqual(['sub.json', 'top.json']);

    // refresh 已预热：后续求值零穿透
    await engine.evaluate('top.json', {});
    expect(calls.length).toBe(2);
  }, 10000);
});

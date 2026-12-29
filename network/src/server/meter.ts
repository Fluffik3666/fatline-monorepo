/**
 * Counting the rows D1 reads and writes for a piece of work, as D1 itself counts them (index entries
 * included), so a member's daily budget can be charged by what their changes cost rather than by how
 * many requests they made. Covers what the server uses: prepare, bind, first, all, run, raw, and batch.
 */

export interface Usage {
  read: number;
  written: number;
  /** Every statement run, when a test asks for them (COST_HEADERS). */
  sql?: Set<string>;
  /** The round trips to D1, when a test asks for them (COST_HEADERS). */
  trips?: Trips;
}

/**
 * Round trips to D1, which is what a request waits for: cost.test.ts holds each hot route to its count.
 */
export interface Trips {
  /** Every call that goes to D1: first, all, run, raw, batch, or exec. A batch is one, however many statements it has. */
  calls: number;
  /**
   * The calls the work waited for one after another: each call's depth is one more than the deepest call
   * that had come back when it was made, and this is the deepest. Calls made together, as in a
   * `Promise.all`, share a depth, so it drops when awaits overlap even though `calls` doesn't.
   */
  waits: number;
  /** The deepest call that has come back so far. */
  back: number;
  /**
   * Set once the answer is ready (`answered`): calls after it, such as a read's daily count, which
   * production sends after answering, are counted in `calls` but nobody waits for them.
   */
  answered?: boolean;
}

/** An empty count, for `Usage.trips`. */
export const noTrips = (): Trips => ({ calls: 0, waits: 0, back: 0 });

const INNER = Symbol("statement");
const USAGE = Symbol("usage");

/** Says the answer is ready, for a metered database: D1 calls after this aren't waits. Nothing for D1 itself. */
export function answered(db: D1Database) {
  const trips = (db as unknown as { [USAGE]?: Usage })[USAGE]?.trips;
  if (trips) trips.answered = true;
}

type Meta = { rows_read?: number; rows_written?: number } | undefined;

/** `db`, with every statement's rows added to `usage`. */
export function meter(db: D1Database, usage: Usage): D1Database {
  const add = (meta: Meta) => {
    usage.read += meta?.rows_read ?? 0;
    usage.written += meta?.rows_written ?? 0;
  };
  // One round trip: counted when made, and its depth settled when it comes back.
  const trip = <T>(call: () => Promise<T>): Promise<T> => {
    const trips = usage.trips;
    if (!trips) return call();
    trips.calls += 1;
    if (trips.answered) return call();
    const depth = trips.back + 1;
    trips.waits = Math.max(trips.waits, depth);
    return call().finally(() => {
      trips.back = Math.max(trips.back, depth);
    });
  };
  const wrap = (statement: D1PreparedStatement): D1PreparedStatement => {
    const wrapped = {
      [INNER]: statement,
      bind: (...values: unknown[]) => wrap(statement.bind(...values)),
      // `first` gives no counts, so it reads the same statement with `all`, which D1 runs in full either way.
      async first(column?: string) {
        const result = await trip(() => statement.all());
        add(result.meta as Meta);
        const row = (result.results[0] ?? null) as Record<string, unknown> | null;
        return column === undefined ? row : (row?.[column] ?? null);
      },
      async all() {
        const result = await trip(() => statement.all());
        add(result.meta as Meta);
        return result;
      },
      async run() {
        const result = await trip(() => statement.run());
        add(result.meta as Meta);
        return result;
      },
      raw: (...args: unknown[]) => trip(() => (statement.raw as (...rest: unknown[]) => Promise<unknown>)(...args)),
    };
    return wrapped as unknown as D1PreparedStatement;
  };
  const unwrap = (statement: D1PreparedStatement) => (statement as unknown as { [INNER]?: D1PreparedStatement })[INNER] ?? statement;
  const metered = {
    [USAGE]: usage,
    prepare: (sql: string) => {
      usage.sql?.add(sql);
      return wrap(db.prepare(sql));
    },
    async batch(statements: D1PreparedStatement[]) {
      const results = await trip(() => db.batch(statements.map(unwrap)));
      for (const result of results) add(result.meta as Meta);
      return results;
    },
    exec: (sql: string) => trip(() => db.exec(sql)),
  };
  return metered as unknown as D1Database;
}

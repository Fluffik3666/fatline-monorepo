/** Stands in for the Workers runtime's `cloudflare:workers`, as much of it as index.ts uses. */
export class WorkerEntrypoint<Env, Props> {
  constructor(protected ctx: { props: Props }, protected env: Env) {}
}

/** The Wrangler config `deploy.ts` writes for one network, worked out from what it's given and nothing else. */

export type Config = Record<string, any>;

/** Fatline's own hosts, which are never a network's. */
const RESERVED = new Set(["account.fatline.tech", "push.fatline.tech", "www.fatline.tech"]);
export const isReserved = (host: string) => RESERVED.has(host);

export interface Deploying {
  /** `wrangler.jsonc`, whose bindings and limits every network has. */
  template: Config;
  /** What the last run wrote, whose settings carry over unless `extra` changes them. */
  previous: Config | null;
  name: string;
  /** The network's own host, or undefined for its workers.dev address. */
  host: string | undefined;
  databaseId: string | undefined;
  pictures: boolean;
  /** Settings given on the command line. */
  extra: Record<string, string>;
}

export function networkConfig({ template, previous, name, host, databaseId, pictures, extra }: Deploying): Config {
  const vars: Record<string, string> = { ...template.vars, ...previous?.vars, ...extra };
  if (host) vars.NETWORK_HOST = host;
  const config: Config = {
    ...template,
    $schema: "../node_modules/wrangler/config-schema.json",
    name,
    main: "../src/server/index.ts",
    assets: { ...template.assets, directory: "../web/dist" },
    d1_databases: [{ binding: "DB", database_name: name, ...(databaseId ? { database_id: databaseId } : {}) }],
    r2_buckets: [{ binding: "MEDIA", bucket_name: `${name}-media` }],
    vars,
  };
  // deploy.ts builds the web app itself, from this folder.
  delete config.build;
  if (!pictures) delete config.r2_buckets;
  for (const key of ["observability", "routes", "workers_dev", "preview_urls"]) if (previous && key in previous) config[key] = previous[key];
  if (host) Object.assign(config, { workers_dev: false, preview_urls: false, routes: [{ pattern: host, custom_domain: true }] });
  // The Fatline account service is on fatline.tech's own Cloudflare account, so anywhere else a deploy naming it would fail.
  if (host?.endsWith(".fatline.tech")) config.services = [{ binding: "ACCOUNT", service: "fatline-account", entrypoint: "Networks", props: { host } }];
  return config;
}

import { SSMClient, GetParameterCommand } from '@aws-sdk/client-ssm';
import { SecretsManagerClient, GetSecretValueCommand } from '@aws-sdk/client-secrets-manager';

// A source is either an SSM parameter path (relative to SECRETS_PREFIX), or a field inside a
// Secrets Manager secret (name relative to SECRETS_PREFIX without the leading slash).
export type SecretSource = string | { secretsManager: string; jsonKey: string };

// Loads secrets into process.env at startup. Pods authenticate through IRSA (the service account's
// IAM role), so no keys are stored. An env var already set (for example from a local .env file) wins.
// Secrets are read once at startup; a rotated value takes effect after a pod restart.
export async function loadSecrets(sources: Record<string, SecretSource>): Promise<void> {
  const prefix = process.env.SECRETS_PREFIX;
  const missing = Object.keys(sources).filter((name) => !process.env[name]);
  if (missing.length === 0) return;
  if (!prefix) throw new Error('SECRETS_PREFIX is not set; cannot load ' + missing.join(', '));

  const region = process.env.AWS_REGION;
  const ssm = new SSMClient({ region });
  const secretsManager = new SecretsManagerClient({ region });
  const smPrefix = prefix.replace(/^\//, '');

  for (const name of missing) {
    const source = sources[name];
    let value: string | undefined;

    if (typeof source === 'string') {
      const Name = `${prefix}/${source}`;
      const result = await ssm.send(new GetParameterCommand({ Name, WithDecryption: true }));
      value = result.Parameter?.Value;
      if (!value) throw new Error(`SSM parameter ${Name} is empty`);
    } else {
      const SecretId = `${smPrefix}/${source.secretsManager}`;
      const result = await secretsManager.send(new GetSecretValueCommand({ SecretId }));
      value = JSON.parse(result.SecretString ?? '{}')[source.jsonKey];
      if (!value) throw new Error(`Secrets Manager secret ${SecretId} has no field ${source.jsonKey}`);
    }

    process.env[name] = value;
  }
}

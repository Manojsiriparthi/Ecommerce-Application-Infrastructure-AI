import { GetParameterCommand, SSMClient } from '@aws-sdk/client-ssm';

// Reads the internal ALB DNS from SSM Parameter Store using the pod's IRSA role.
// Only successful lookups are cached, so a parameter written after pod start is picked up on the next request.
const ssm = new SSMClient({ region: process.env.AWS_REGION });
let cachedBaseUrl: Promise<string> | null = null;

export function getInternalApiUrl(): Promise<string> {
  if (!cachedBaseUrl) {
    const prefix = process.env.SECRETS_PREFIX;
    if (!prefix) {
      return Promise.reject(new Error('SECRETS_PREFIX is not set'));
    }
    const name = `${prefix}/alb/internal-dns`;

    cachedBaseUrl = ssm
      .send(new GetParameterCommand({ Name: name }))
      .then((res) => {
        const value = res.Parameter?.Value?.trim();
        if (!value || value.startsWith('<')) {
          throw new Error(`SSM parameter ${name} has no internal ALB DNS value`);
        }
        return value.startsWith('http') ? value : `http://${value}`;
      })
      .catch((error) => {
        cachedBaseUrl = null;
        throw error;
      });
  }
  return cachedBaseUrl;
}

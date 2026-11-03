import 'dotenv/config';
import { loadSecrets } from './secrets';

// Secrets must be in process.env before PrismaClient (DATABASE_URL) and the JWT/Redis clients are read,
// so the app module is imported only after they are loaded.
loadSecrets({
  DATABASE_URL: 'db/cart-url',
  JWT_SECRET: 'app/jwt-secret',
  REDIS_AUTH_TOKEN: { secretsManager: 'redis/auth-token', jsonKey: 'auth_token' },
  REDIS_HOST: 'redis/primary-endpoint',
  REDIS_PORT: 'redis/port',
})
  .then(() => import('./server'))
  .catch((err) => {
    console.error('cart-service failed to start:', err);
    process.exit(1);
  });

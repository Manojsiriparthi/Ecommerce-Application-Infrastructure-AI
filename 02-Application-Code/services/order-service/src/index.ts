import 'dotenv/config';
import { loadSecrets } from './secrets';

// Secrets must be in process.env before PrismaClient (DATABASE_URL) and the JWT/internal key are read,
// so the app module is imported only after they are loaded.
loadSecrets({
  DATABASE_URL: 'db/order-url',
  JWT_SECRET: 'app/jwt-secret',
  INTERNAL_SERVICE_KEY: 'app/internal-service-key',
  SNS_TOPIC_ARN: 'sns/topic-arn',
})
  .then(() => import('./server'))
  .catch((err) => {
    console.error('order-service failed to start:', err);
    process.exit(1);
  });

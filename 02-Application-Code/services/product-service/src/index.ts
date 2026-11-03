import 'dotenv/config';
import { loadSecrets } from './secrets';

// PrismaClient reads DATABASE_URL when it is created, so the app module is imported only after it is loaded.
loadSecrets({
  DATABASE_URL: 'db/product-url',
  SNS_TOPIC_ARN: 'sns/topic-arn',
})
  .then(() => import('./server'))
  .catch((err) => {
    console.error('product-service failed to start:', err);
    process.exit(1);
  });

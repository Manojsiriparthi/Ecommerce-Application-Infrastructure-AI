import 'dotenv/config';
import { loadSecrets } from './secrets';

// SNS topic and SES sender are read from SSM at startup, so the server module is imported only after they are loaded.
loadSecrets({
  SNS_TOPIC_ARN: 'sns/topic-arn',
  SES_FROM_EMAIL: 'app/ses-from-email',
})
  .then(() => import('./server'))
  .catch((err) => {
    console.error('notification-service failed to start:', err);
    process.exit(1);
  });

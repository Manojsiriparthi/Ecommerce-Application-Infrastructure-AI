import { NextRequest, NextResponse } from 'next/server';
import { getInternalApiUrl } from '../../../lib/internal-api';

// Node runtime (not Edge) so the AWS SDK can read the internal ALB DNS from SSM.
// Static routes such as app/api/region/route.ts take precedence over this catch-all.
export const runtime = 'nodejs';
export const dynamic = 'force-dynamic';

async function proxy(request: NextRequest) {
  const { pathname, search } = request.nextUrl;

  let baseUrl: string;
  try {
    baseUrl = await getInternalApiUrl();
  } catch (error) {
    console.error('[api-proxy] internal ALB DNS unavailable:', error);
    return NextResponse.json(
      { message: 'Service unavailable — backend URL not configured' },
      { status: 503 }
    );
  }

  const upstreamUrl = `${baseUrl}${pathname}${search}`;

  try {
    const upstreamResponse = await fetch(upstreamUrl, {
      method: request.method,
      headers: {
        'content-type': request.headers.get('content-type') || 'application/json',
        'authorization': request.headers.get('authorization') || '',
        'x-forwarded-for': request.headers.get('x-forwarded-for') || '',
      },
      body: ['GET', 'HEAD'].includes(request.method) ? undefined : await request.text(),
      cache: 'no-store',
    });

    const responseBody = await upstreamResponse.text();

    return new NextResponse(responseBody, {
      status: upstreamResponse.status,
      headers: {
        'content-type': upstreamResponse.headers.get('content-type') || 'application/json',
      },
    });
  } catch (error) {
    console.error(`[api-proxy] proxy error for ${upstreamUrl}:`, error);
    return NextResponse.json(
      { message: 'Unable to connect to the backend service' },
      { status: 502 }
    );
  }
}

export { proxy as GET, proxy as POST, proxy as PUT, proxy as PATCH, proxy as DELETE };

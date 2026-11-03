/** @type {import('next').NextConfig} */

// API proxying is handled by app/api/[...path]/route.ts (NOT rewrites).
// rewrites() are evaluated at build time, but the internal ALB DNS is only
// known at runtime, so the route handler reads it from SSM per pod.

const nextConfig = {
  output: 'standalone',
};

module.exports = nextConfig;

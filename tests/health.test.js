const request = require('supertest');
const app = require('../src/app');

describe('Health Check API', () => {
  test('GET /health should return 200 and healthy status', async () => {
    const response = await request(app).get('/health');

    expect(response.statusCode).toBe(200);
    expect(response.body.status).toBe('healthy');
  });

  test('responses do not expose the X-Powered-By header', async () => {
    const response = await request(app).get('/health');

    expect(response.headers['x-powered-by']).toBeUndefined();
  });

  test('unknown routes return 404', async () => {
    const response = await request(app).get('/does-not-exist');

    expect(response.statusCode).toBe(404);
  });
});
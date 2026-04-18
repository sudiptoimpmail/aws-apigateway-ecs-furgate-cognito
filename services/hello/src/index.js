const express = require('express');
const app = express();
app.use(express.json());

// Public — no auth required
app.get('/health', (req, res) => {
  res.json({ status: 'healthy', service: 'hello' });
});

// Protected — API Gateway will validate JWT before reaching here.
// This service just echoes back what it receives.
app.get('/hello', (req, res) => {
  res.json({
    message: 'Hello from behind API Gateway',
    // API GW forwards the JWT claims as headers — your app can trust them
    user: req.headers['x-user-email'] || 'unknown',
    timestamp: new Date().toISOString()
  });
});

app.get('/hello/:name', (req, res) => {
  res.json({
    message: `Hello, ${req.params.name}`,
    timestamp: new Date().toISOString()
  });
});

app.post('/hello', (req, res) => {
  res.status(201).json({
    received: req.body,
    timestamp: new Date().toISOString()
  });
});

process.on('SIGTERM', () => process.exit(0));

app.listen(3000, () => console.log('hello-service :3000'));

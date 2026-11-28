const express = require('express');

const app = express();

// Do not advertise the framework/version to clients
app.disable('x-powered-by');

app.use(express.json());

app.get('/health', (req, res) => {
  res.status(200).json({
    status: 'healthy',
    message: 'Henkel assessment API is running'
  });
});

module.exports = app;
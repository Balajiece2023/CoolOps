const { app } = require('../backend/dist/src/app');

module.exports = function handler(req, res) {
  return app(req, res);
};

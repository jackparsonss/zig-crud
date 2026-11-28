INSERT INTO users (username, password)
VALUES ($1, $2)
ON CONFLICT (username) DO NOTHING;

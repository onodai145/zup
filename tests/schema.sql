-- Schema of the uPste tables zup touches, as left by the Laravel migrations
-- in lwatsondev/uPste (database/migrations, 2015-12-09 .. 2016-07-26).
-- Only for the throwaway test database; production schema is never changed by zup.
-- Charset/collation follow the application's Laravel 5.2 config/database.php
-- (charset utf8, collation utf8_bin): utf8 means 3-byte utf8mb3, so 4-byte
-- characters (emoji) are rejected in strict mode. utf8mb3 is the explicit spelling of `utf8`.
CREATE TABLE users (
  id int unsigned NOT NULL AUTO_INCREMENT,
  name varchar(255) NOT NULL,
  email varchar(255) NOT NULL,
  apikey varchar(64) NOT NULL,
  password varchar(255) NOT NULL,
  admin tinyint(1) NOT NULL DEFAULT 0,
  enabled tinyint(1) NOT NULL DEFAULT 0,
  banned tinyint(1) NOT NULL DEFAULT 0,
  remember_token varchar(100) DEFAULT NULL,
  created_at timestamp NULL DEFAULT NULL,
  updated_at timestamp NULL DEFAULT NULL,
  confirmed tinyint(1) NOT NULL DEFAULT 0,
  confirmation_code varchar(32) DEFAULT NULL,
  PRIMARY KEY (id),
  UNIQUE KEY users_name_unique (name),
  UNIQUE KEY users_email_unique (email),
  UNIQUE KEY users_apikey_unique (apikey)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_bin;

CREATE TABLE uploads (
  id int unsigned NOT NULL AUTO_INCREMENT,
  user_id int unsigned NOT NULL,
  hash varchar(40) NOT NULL,
  name varchar(32) NOT NULL,
  size bigint unsigned NOT NULL,
  original_name varchar(255) NOT NULL,
  created_at timestamp NULL DEFAULT NULL,
  updated_at timestamp NULL DEFAULT NULL,
  original_hash varchar(40) NOT NULL,
  views bigint unsigned NOT NULL DEFAULT 0,
  PRIMARY KEY (id),
  UNIQUE KEY uploads_name_unique (name),
  KEY uploads_user_id_foreign (user_id),
  CONSTRAINT uploads_user_id_foreign FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_bin;


CREATE TABLE preferences (
  user_id int unsigned NOT NULL,
  timezone varchar(255) NOT NULL DEFAULT 'UTC',
  pagination_items int NOT NULL DEFAULT 6,
  created_at timestamp NULL DEFAULT NULL,
  updated_at timestamp NULL DEFAULT NULL,
  KEY preferences_user_id_foreign (user_id),
  CONSTRAINT preferences_user_id_foreign FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_bin;

CREATE TABLE password_resets (
  email varchar(255) NOT NULL,
  token varchar(255) NOT NULL,
  created_at timestamp NOT NULL DEFAULT CURRENT_TIMESTAMP,
  KEY password_resets_email_index (email),
  KEY password_resets_token_index (token)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb3 COLLATE=utf8mb3_bin;

-- Least-privilege account zup runs as (spec section 6).
CREATE USER 'zup'@'%' IDENTIFIED BY 'zup-test-pw';
GRANT SELECT ON upste.users TO 'zup'@'%';
-- The web UI rehashes a password at login (spec 2a, section 4): these two columns, nothing else of users.
GRANT UPDATE (password, updated_at) ON upste.users TO 'zup'@'%';
GRANT SELECT, INSERT, UPDATE, DELETE ON upste.uploads TO 'zup'@'%';
-- Web UI (spec 2b): a new API key, and the preferences page.
GRANT UPDATE (apikey, updated_at) ON upste.users TO 'zup'@'%';
GRANT SELECT, INSERT, UPDATE ON upste.preferences TO 'zup'@'%';

-- Web UI (spec 2c): the admin pages ban and delete users.
GRANT UPDATE (banned, updated_at) ON upste.users TO 'zup'@'%';
GRANT DELETE ON upste.users TO 'zup'@'%';

-- Web UI (spec 2d): password reset tokens.
GRANT SELECT, INSERT, DELETE ON upste.password_resets TO 'zup'@'%';
-- ...and the new password comes with a new remember token, so PHP's "Remember Me" cookies end too.
GRANT UPDATE (remember_token) ON upste.users TO 'zup'@'%';

-- Web UI (spec 2d): registration, the confirmation of an address, and the approval of an account.
GRANT INSERT (id, name, email, apikey, password, admin, enabled, confirmed, confirmation_code, created_at, updated_at) ON upste.users TO 'zup'@'%';
GRANT UPDATE (confirmed, confirmation_code, enabled) ON upste.users TO 'zup'@'%';

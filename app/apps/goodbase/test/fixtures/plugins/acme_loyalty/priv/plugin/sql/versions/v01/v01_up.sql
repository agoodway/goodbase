CREATE SCHEMA $SCHEMA$;
--SPLIT--
CREATE TABLE $SCHEMA$.schema_version (id integer PRIMARY KEY);
--SPLIT--
CREATE TABLE $SCHEMA$.awards (
  account_id uuid NOT NULL, order_id text NOT NULL, event_id text NOT NULL,
  effect_key text NOT NULL, points integer NOT NULL,
  PRIMARY KEY (account_id, order_id), UNIQUE (account_id, effect_key)
);

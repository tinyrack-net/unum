-- A backend-only GET grant never authorizes third-party frontend code.
UPDATE pods SET internet=0, revision=revision+1 WHERE internet=1;

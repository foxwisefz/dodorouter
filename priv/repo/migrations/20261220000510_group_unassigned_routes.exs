defmodule DodoRouter.Repo.Migrations.GroupUnassignedRoutes do
  use Ecto.Migration

  def up do
    # Never broaden access on an existing application. Give each owner a new
    # application containing only routes that had no memberships at upgrade.
    execute """
    WITH unassigned AS (
      SELECT r.id, r.user_id FROM routers r
      WHERE NOT EXISTS (SELECT 1 FROM client_app_routers m WHERE m.router_id = r.id)
    ), owners AS (
      SELECT DISTINCT user_id FROM unassigned
    ), created AS (
      INSERT INTO client_apps (id, user_id, name, inserted_at, updated_at)
      SELECT gen_random_uuid(), o.user_id,
             CASE WHEN EXISTS (SELECT 1 FROM client_apps a WHERE a.user_id = o.user_id)
               THEN (
                 SELECT CASE WHEN i = 1 THEN 'Existing routes' ELSE 'Existing routes ' || i END
                 FROM generate_series(1, 1 + (
                   SELECT count(*) FROM client_apps x WHERE x.user_id = o.user_id
                 )) i
                 WHERE NOT EXISTS (
                   SELECT 1 FROM client_apps x
                   WHERE x.user_id = o.user_id
                     AND x.name = CASE WHEN i = 1 THEN 'Existing routes' ELSE 'Existing routes ' || i END
                 )
                 ORDER BY i LIMIT 1
               )
               ELSE 'My application' END,
             now(), now()
      FROM owners o
      RETURNING id, user_id
    )
    INSERT INTO client_app_routers (client_app_id, router_id)
    SELECT c.id, u.id FROM created c JOIN unassigned u USING (user_id)
    """
  end

  # Preserve any memberships edited after the upgrade.
  def down, do: :ok
end

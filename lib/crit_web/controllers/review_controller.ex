defmodule CritWeb.ReviewController do
  use CritWeb, :controller

  def set_name(conn, %{"name" => name}) do
    case Crit.DisplayName.parse(name) do
      {:error, :blank} ->
        conn |> put_status(422) |> json(%{error: "name cannot be blank"})

      {:error, :reserved} ->
        conn |> put_status(422) |> json(%{error: "names ending in [bot] are reserved"})

      {:ok, name} ->
        scope = conn.assigns.current_scope

        conn =
          if scope.identity && scope.user == nil do
            Crit.Reviews.update_display_name(scope, name)

            for {_id, token} <- Crit.Reviews.reviews_for_identity(scope) do
              Phoenix.PubSub.broadcast(
                Crit.PubSub,
                "review:#{token}",
                {:display_name_changed, %{identity: scope.identity, name: name}}
              )
            end

            put_session(conn, "display_name", name)
          else
            conn
          end

        json(conn, %{ok: true})
    end
  end

  def set_name(conn, _params) do
    conn |> put_status(422) |> json(%{error: "name is required"})
  end
end

defmodule Healer.Approvals.CLI do
  @moduledoc """
  The operator's commands for approvers, as text: `mix healer.approvers ...`,
  or `Healer.Approvals.CLI.run(argv)` in a remote shell of a release.

      list
      add <id> --by <you> [--name <name>] --role <glob=role> ... [--relay <webhook>] ...
      token <id> --by <you>          a new personal token, printed once; older ones are revoked
      oidc <id> --issuer <url> --subject <sub> --by <you>
                                     sign in with this OIDC identity (Healer.Approvals.OIDC)
      revoke <id> --by <you>         revoke every token and OIDC link of the approver, and
                                     its OIDC sign-in by email and webhook relays until `add`
      disable <id> --by <you>        the approver can no longer answer anything

  Roles: `approve`, `deny`, `kill_switch` and `policy_reload` (scope `*` only), each for a
  patient glob: `--role 'checkout/*=approve' --role '*=deny'`. `add` on an
  existing approver replaces its name (if given), roles and relays.
  """

  alias Healer.Approvals.Approvers

  @usage """
  usage: mix healer.approvers <command>

    list
    add <id> --by <you> [--name <name>] --role <glob=role> ... [--relay <webhook-id>] ...
    token <id> --by <you>       print a new personal token (once); older ones are revoked
    oidc <id> --issuer <url> --subject <sub> --by <you>
                                link an OIDC identity (the issuer exactly as configured, the sub claim)
    revoke <id> --by <you>      revoke every token and OIDC link of the approver, and its
                                OIDC sign-in by email and webhook relays until `add`
    disable <id> --by <you>     the approver can no longer answer

  roles: approve | deny | kill_switch | policy_reload (the last two scope * only),
         e.g. --role 'checkout/*=approve'
  """

  @spec run([String.t()]) :: {:ok, String.t()} | {:error, String.t()}
  def run(argv) do
    {opts, args, bad} =
      OptionParser.parse(argv,
        strict: [
          by: :string,
          name: :string,
          role: :keep,
          relay: :keep,
          issuer: :string,
          subject: :string
        ]
      )

    if bad == [], do: command(args, opts), else: {:error, @usage}
  end

  defp command(["list"], _opts) do
    case Approvers.list() do
      [] ->
        {:ok, "No approvers."}

      list ->
        {:ok,
         Enum.map_join(list, "\n", fn a ->
           roles = Enum.map_join(a.roles, " ", &"#{&1["scope"]}=#{&1["role"]}")
           creds = Approvers.credentials(a.id)
           tokens = Enum.count(creds, &(&1.method == "token"))
           oidc = for c <- creds, c.method == "oidc", do: c.subject

           state =
             cond do
               a.disabled_at -> "disabled"
               a.revoked_at -> "revoked"
               true -> "enabled"
             end

           "#{a.id}  #{inspect(a.name)}  #{state}  roles: #{roles}  " <>
             "relays: #{Enum.join(a.relays, ",")}  active tokens: #{tokens}" <>
             if(oidc == [], do: "", else: "  oidc: #{Enum.join(oidc, " ")}")
         end)}
    end
  end

  defp command(["add", id], opts) do
    case Approvers.save(id,
           by: opts[:by],
           name: opts[:name],
           roles: Keyword.get_values(opts, :role),
           relays: Keyword.get_values(opts, :relay)
         ) do
      {:ok, a} ->
        {:ok, "Saved: #{a.id} (#{Enum.map_join(a.roles, " ", &"#{&1["scope"]}=#{&1["role"]}")})."}

      {:error, why} ->
        {:error, "Not saved: #{why}."}
    end
  end

  defp command(["token", id], opts) do
    case Approvers.issue_token(id, by: opts[:by]) do
      {:ok, token} ->
        {:ok,
         "Token for #{id} (shown once; store it like a password, e.g. in a file with mode 0600):\n" <>
           token}

      {:error, why} ->
        {:error, "No token: #{why}."}
    end
  end

  defp command(["oidc", id], opts) do
    case Approvers.link_oidc(id, by: opts[:by], issuer: opts[:issuer], subject: opts[:subject]) do
      {:ok, _cred} -> {:ok, "Linked: #{id} signs in as #{opts[:subject]} at #{opts[:issuer]}."}
      {:error, why} -> {:error, "Not linked: #{why}."}
    end
  end

  defp command(["revoke", id], opts) do
    case Approvers.revoke(id, by: opts[:by]) do
      :ok ->
        {:ok, "Revoked every token and OIDC link of #{id}; no email sign-in or relays until add."}

      {:error, why} ->
        {:error, "Not revoked: #{why}."}
    end
  end

  defp command(["disable", id], opts) do
    case Approvers.disable(id, by: opts[:by]) do
      :ok -> {:ok, "Disabled: #{id}."}
      {:error, why} -> {:error, "Not disabled: #{why}."}
    end
  end

  defp command(_args, _opts), do: {:error, @usage}
end

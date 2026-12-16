defmodule Epix.Tools do
  @moduledoc """
  The model-facing tool set (req_llm `Tool` structs) and the host-side dispatch.

  The model never executes anything directly: it emits tool calls, and the loop
  driver (`Epix.Runner` via `Epix.Session`) routes them through `dispatch/3` into
  the Lua sandbox. The req_llm `:callback` is unused (we drive execution
  ourselves), so it is a stub.
  """

  alias Epix.Lua.Sandbox
  alias ReqLLM.Tool

  @doc "Returns the list of req_llm tool definitions to advertise to the model."
  @spec specs() :: [Tool.t()]
  def specs() do
    [
      tool!(
        name: "lua_eval",
        description:
          "Evaluate a one-shot Lua snippet in the sandbox and return its result. " <>
            "Use `return X` to produce output. The sandbox APIs documented in the " <>
            "system prompt are available. Compile and runtime errors are returned " <>
            "so you can fix and retry.",
        parameter_schema: %{
          "type" => "object",
          "properties" => %{
            "code" => %{"type" => "string", "description" => "Lua source to evaluate."}
          },
          "required" => ["code"]
        }
      ),
      tool!(
        name: "lua_define_tool",
        description:
          "Define a reusable Lua tool and store it for later use. The body is a Lua " <>
            "function body: parameters are in scope as locals, the sandbox APIs " <>
            "documented in the system prompt are available, and `return` produces " <>
            "the result. Validated for compile errors.",
        parameter_schema: %{
          "type" => "object",
          "properties" => %{
            "name" => %{"type" => "string", "description" => "Identifier for the tool."},
            "description" => %{"type" => "string", "description" => "What the tool does."},
            "params" => %{
              "type" => "array",
              "items" => %{"type" => "string"},
              "description" => "Ordered parameter names usable as locals in the body."
            },
            "code" => %{"type" => "string", "description" => "Lua function body."}
          },
          "required" => ["name", "description", "code"]
        }
      ),
      tool!(
        name: "lua_run_tool",
        description: "Run a previously defined Lua tool by name with an argument map.",
        parameter_schema: %{
          "type" => "object",
          "properties" => %{
            "name" => %{"type" => "string", "description" => "Name of a defined tool."},
            "arguments" => %{
              "type" => "object",
              "description" => "Map of parameter name to value.",
              "additionalProperties" => true
            }
          },
          "required" => ["name"]
        }
      ),
      tool!(
        name: "lua_list_tools",
        description: "List the Lua tools that have been defined so far.",
        parameter_schema: %{"type" => "object", "properties" => %{}}
      ),
      tool!(
        name: "list_namespaces",
        description:
          "List the namespaces you can currently access. Pass one as the " <>
            "`namespace` argument to the `kv.*` and `fs.*` functions in your Lua.",
        parameter_schema: %{"type" => "object", "properties" => %{}}
      )
    ]
  end

  # The string arguments each tool cannot run without. A call missing one is
  # answered with what it lacks rather than routed, so a model that dropped or
  # misnamed an argument learns which, instead of reading that its tool does not
  # exist.
  @needs %{
    "lua_eval" => ["code"],
    "lua_define_tool" => ["name", "code"],
    "lua_run_tool" => ["name"]
  }

  @doc """
  Routes a tool call (by name) into the sandbox. Returns `{:ok | :error, text}`.
  A Lua run stops as soon as `abort` (the run's `Epix.Abort` token) is cancelled.
  """
  @spec dispatch(String.t(), map(), GenServer.server(), Epix.Abort.t() | nil) ::
          {:ok, String.t()} | {:error, String.t()}
  def dispatch(name, args, sandbox, abort \\ nil) do
    case Enum.reject(Map.get(@needs, name, []), &is_binary(args[&1])) do
      [] ->
        route(name, args, sandbox, abort)

      lacking ->
        {:error, "#{name} needs #{Enum.map_join(lacking, " and ", &"`#{&1}`")} as a string"}
    end
  end

  defp route("lua_eval", %{"code" => code}, sandbox, abort),
    do: Sandbox.eval(sandbox, code, Sandbox.run_timeout(), abort)

  defp route("lua_define_tool", args, sandbox, _abort) do
    case Sandbox.define_tool(
           sandbox,
           args["name"],
           args["description"] || "",
           args["params"] || [],
           args["code"] || ""
         ) do
      :ok -> {:ok, "Defined tool #{inspect(args["name"])}."}
      {:error, message} -> {:error, message}
    end
  end

  defp route("lua_run_tool", args, sandbox, abort) do
    arguments = args["arguments"] || %{}
    Sandbox.run_tool(sandbox, args["name"], arguments, Sandbox.run_timeout(), abort)
  end

  defp route("lua_list_tools", _args, sandbox, _abort) do
    case Sandbox.list_tools(sandbox) do
      [] ->
        {:ok, "No tools defined yet."}

      tools ->
        {:ok,
         Enum.map_join(tools, "\n", fn t ->
           "- #{t.name}(#{Enum.join(t.params, ", ")}): #{t.description}"
         end)}
    end
  end

  defp route("list_namespaces", _args, sandbox, _abort) do
    case Sandbox.namespaces(sandbox) do
      [] -> {:ok, "No namespaces are currently accessible."}
      namespaces -> {:ok, Enum.map_join(namespaces, "\n", &"- #{&1}")}
    end
  end

  defp route(name, _args, _sandbox, _abort), do: {:error, "unknown tool: #{name}"}

  defp tool!(opts) do
    Tool.new!(Keyword.put(opts, :callback, &__MODULE__.stub/1))
  end

  @doc false
  # Unused: the agent loop drives execution via dispatch/3, not req_llm callbacks.
  @spec stub(map()) :: {:error, String.t()}
  def stub(_args), do: {:error, "dispatched by host"}
end

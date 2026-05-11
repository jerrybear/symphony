defmodule SymphonyElixir.GitHub.Client do
  @moduledoc """
  GitHub Projects v2 GraphQL client for Symphony.
  """

  require Logger
  alias SymphonyElixir.{Config, Tracker.Issue}

  @page_size 50

  @project_items_query """
  query SymphonyGitHubProjectItems($owner: String!, $repo: String!, $projectNumber: Int!, $cursor: String) {
    repository(owner: $owner, name: $repo) {
      projectV2(number: $projectNumber) {
        items(first: 50, after: $cursor) {
          nodes {
            id
            content {
              ... on Issue {
                id
                number
                title
                body
                url
                labels(first: 20) { nodes { name } }
                createdAt
                updatedAt
              }
            }
            fieldValues(first: 10) {
              nodes {
                ... on ProjectV2ItemFieldSingleSelectValue {
                  name
                  field { ... on ProjectV2SingleSelectField { name } }
                }
              }
            }
          }
          pageInfo { hasNextPage endCursor }
        }
      }
    }
  }
  """

  @issue_states_query """
  query SymphonyGitHubIssueStates($ids: [ID!]!) {
    nodes(ids: $ids) {
      ... on Issue {
        id
        number
        title
        projectItems(first: 5) {
          nodes {
            project { number }
            fieldValues(first: 10) {
              nodes {
                ... on ProjectV2ItemFieldSingleSelectValue {
                  name
                  field { ... on ProjectV2SingleSelectField { name } }
                }
              }
            }
          }
        }
      }
    }
  }
  """

  @project_info_query """
  query SymphonyGitHubProjectInfo($owner: String!, $repo: String!, $projectNumber: Int!, $issueId: ID!) {
    repository(owner: $owner, name: $repo) {
      projectV2(number: $projectNumber) {
        id
        field(name: "Status") {
          ... on ProjectV2SingleSelectField {
            id
            options { id name }
          }
        }
      }
    }
    node(id: $issueId) {
      ... on Issue {
        projectItems(first: 5) {
          nodes {
            id
            project { number }
          }
        }
      }
    }
  }
  """

  @update_status_mutation """
  mutation SymphonyGitHubUpdateStatus($projectId: ID!, $itemId: ID!, $fieldId: ID!, $optionId: String!) {
    updateProjectV2ItemFieldValue(input: {
      projectId: $projectId
      itemId: $itemId
      fieldId: $fieldId
      value: { singleSelectOptionId: $optionId }
    }) {
      projectV2Item { id }
    }
  }
  """

  @add_comment_mutation """
  mutation SymphonyGitHubAddComment($issueId: ID!, $body: String!) {
    addComment(input: {subjectId: $issueId, body: $body}) {
      commentEdge { node { id } }
    }
  }
  """

  @spec fetch_candidate_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues do
    with {:ok, {owner, repo_name, project_number}} <- github_config() do
      active_states = MapSet.new(Enum.map(Config.settings!().tracker.active_states, &String.downcase/1))
      fetch_all_project_items(owner, repo_name, project_number, active_states)
    end
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states([]), do: {:ok, []}

  def fetch_issues_by_states(state_names) when is_list(state_names) do
    with {:ok, {owner, repo_name, project_number}} <- github_config() do
      filter = MapSet.new(Enum.map(state_names, &String.downcase/1))
      fetch_all_project_items(owner, repo_name, project_number, filter)
    end
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids([]), do: {:ok, []}

  def fetch_issue_states_by_ids(issue_ids) when is_list(issue_ids) do
    with {:ok, {_owner, repo_name, project_number}} <- github_config() do
      issue_ids
      |> Enum.uniq()
      |> Enum.chunk_every(@page_size)
      |> Enum.reduce_while({:ok, []}, fn batch, {:ok, acc} ->
        case fetch_issue_states_batch(batch, repo_name, project_number) do
          {:ok, issues} -> {:cont, {:ok, acc ++ issues}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body) when is_binary(issue_id) and is_binary(body) do
    with {:ok, result} <- graphql(@add_comment_mutation, %{issueId: issue_id, body: body}) do
      if get_in(result, ["data", "addComment", "commentEdge", "node", "id"]) do
        :ok
      else
        {:error, :comment_create_failed}
      end
    end
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name) when is_binary(issue_id) and is_binary(state_name) do
    with {:ok, {owner, repo_name, project_number}} <- github_config(),
         {:ok, project_id, field_id, option_id, item_id} <-
           fetch_update_metadata(owner, repo_name, project_number, issue_id, state_name),
         {:ok, result} <-
           graphql(@update_status_mutation, %{
             projectId: project_id,
             itemId: item_id,
             fieldId: field_id,
             optionId: option_id
           }) do
      if get_in(result, ["data", "updateProjectV2ItemFieldValue", "projectV2Item", "id"]) do
        :ok
      else
        {:error, :status_update_failed}
      end
    end
  end

  @spec graphql(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def graphql(query, variables \\ %{}) when is_binary(query) and is_map(variables) do
    payload = %{"query" => query, "variables" => variables}

    with {:ok, headers} <- github_headers(),
         {:ok, %{status: 200, body: body}} <- post_request(payload, headers) do
      case body do
        %{"errors" => errors} ->
          Logger.error("GitHub GraphQL errors: #{inspect(errors)}")
          {:error, {:github_graphql_errors, errors}}

        _ ->
          {:ok, body}
      end
    else
      {:ok, response} ->
        Logger.error("GitHub API request failed status=#{response.status}")
        {:error, {:github_api_status, response.status}}

      {:error, reason} ->
        Logger.error("GitHub API request failed: #{inspect(reason)}")
        {:error, {:github_api_request, reason}}
    end
  end

  # Private

  defp fetch_all_project_items(owner, repo_name, project_number, filter_states) do
    fetch_project_items_page(owner, repo_name, project_number, nil, [], filter_states)
  end

  defp fetch_project_items_page(owner, repo_name, project_number, cursor, acc, filter_states) do
    with {:ok, body} <-
           graphql(@project_items_query, %{
             owner: owner,
             repo: repo_name,
             projectNumber: project_number,
             cursor: cursor
           }),
         {:ok, issues, page_info} <- decode_items_page(body, repo_name, filter_states) do
      updated_acc = Enum.reverse(issues, acc)

      case page_info do
        %{has_next_page: true, end_cursor: next} when is_binary(next) ->
          fetch_project_items_page(owner, repo_name, project_number, next, updated_acc, filter_states)

        _ ->
          {:ok, Enum.reverse(updated_acc)}
      end
    end
  end

  defp decode_items_page(body, repo_name, filter_states) do
    case body do
      %{
        "data" => %{
          "repository" => %{
            "projectV2" => %{
              "items" => %{"nodes" => nodes, "pageInfo" => page_info}
            }
          }
        }
      } ->
        issues =
          nodes
          |> Enum.map(&normalize_project_item(&1, repo_name))
          |> Enum.reject(&is_nil/1)
          |> Enum.filter(&MapSet.member?(filter_states, String.downcase(&1.state || "")))

        {:ok, issues,
         %{
           has_next_page: page_info["hasNextPage"] == true,
           end_cursor: page_info["endCursor"]
         }}

      %{"errors" => errors} ->
        {:error, {:github_graphql_errors, errors}}

      _ ->
        {:error, :github_unknown_payload}
    end
  end

  defp fetch_issue_states_batch(ids, repo_name, project_number) do
    with {:ok, body} <- graphql(@issue_states_query, %{ids: ids}) do
      case body do
        %{"data" => %{"nodes" => nodes}} ->
          issues =
            nodes
            |> Enum.map(&normalize_issue_state_node(&1, repo_name, project_number))
            |> Enum.reject(&is_nil/1)

          {:ok, issues}

        _ ->
          {:error, :github_unknown_payload}
      end
    end
  end

  defp fetch_update_metadata(owner, repo_name, project_number, issue_id, state_name) do
    with {:ok, body} <-
           graphql(@project_info_query, %{
             owner: owner,
             repo: repo_name,
             projectNumber: project_number,
             issueId: issue_id
           }) do
      project_data = get_in(body, ["data", "repository", "projectV2"])
      issue_node = get_in(body, ["data", "node"])

      with {:ok, project_id} <- extract_project_id(project_data),
           {:ok, field_id, option_id} <- extract_field_and_option(project_data, state_name),
           {:ok, item_id} <- extract_item_id(issue_node, project_number) do
        {:ok, project_id, field_id, option_id, item_id}
      else
        {:error, :option_not_found} -> {:error, {:github_status_option_not_found, state_name}}
        {:error, :item_not_found} -> {:error, {:github_project_item_not_found, issue_id}}
        other -> other
      end
    end
  end

  defp extract_project_id(%{"id" => id}) when is_binary(id), do: {:ok, id}
  defp extract_project_id(_), do: {:error, :project_not_found}

  defp extract_field_and_option(
         %{"field" => %{"id" => field_id, "options" => options}},
         state_name
       ) do
    normalized = String.downcase(state_name)

    case Enum.find(options, fn opt -> String.downcase(opt["name"]) == normalized end) do
      %{"id" => option_id} -> {:ok, field_id, option_id}
      nil -> {:error, :option_not_found}
    end
  end

  defp extract_field_and_option(_, _), do: {:error, :field_not_found}

  defp extract_item_id(%{"projectItems" => %{"nodes" => items}}, project_number) do
    case Enum.find(items, fn item -> get_in(item, ["project", "number"]) == project_number end) do
      %{"id" => item_id} -> {:ok, item_id}
      nil -> {:error, :item_not_found}
    end
  end

  defp extract_item_id(_, _), do: {:error, :item_not_found}

  defp normalize_project_item(
         %{"content" => content, "fieldValues" => %{"nodes" => field_values}},
         repo_name
       )
       when is_map(content) do
    state = extract_status_field(field_values)
    normalize_issue_content(content, repo_name, state)
  end

  defp normalize_project_item(_, _), do: nil

  defp normalize_issue_state_node(
         %{
           "id" => id,
           "number" => number,
           "title" => title,
           "projectItems" => %{"nodes" => items}
         },
         repo_name,
         project_number
       )
       when is_binary(id) do
    state =
      items
      |> Enum.find(fn item -> get_in(item, ["project", "number"]) == project_number end)
      |> case do
        %{"fieldValues" => %{"nodes" => fv}} -> extract_status_field(fv)
        _ -> nil
      end

    %Issue{
      id: id,
      identifier: "#{repo_name}-#{number}",
      title: title,
      state: state
    }
  end

  defp normalize_issue_state_node(_, _, _), do: nil

  defp normalize_issue_content(
         %{"id" => id, "number" => number, "title" => title} = content,
         repo_name,
         state
       )
       when is_binary(id) and is_integer(number) and is_binary(title) do
    %Issue{
      id: id,
      identifier: "#{repo_name}-#{number}",
      title: title,
      description: content["body"],
      state: state,
      url: content["url"],
      labels: extract_labels(content),
      blocked_by: [],
      assigned_to_worker: true,
      created_at: parse_datetime(content["createdAt"]),
      updated_at: parse_datetime(content["updatedAt"])
    }
  end

  defp normalize_issue_content(_, _, _), do: nil

  defp extract_status_field(field_values) when is_list(field_values) do
    Enum.find_value(field_values, fn
      %{"name" => name, "field" => %{"name" => "Status"}} when is_binary(name) -> name
      _ -> nil
    end)
  end

  defp extract_status_field(_), do: nil

  defp extract_labels(%{"labels" => %{"nodes" => labels}}) when is_list(labels) do
    labels |> Enum.map(& &1["name"]) |> Enum.reject(&is_nil/1) |> Enum.map(&String.downcase/1)
  end

  defp extract_labels(_), do: []

  defp parse_datetime(nil), do: nil

  defp parse_datetime(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp github_config do
    tracker = Config.settings!().tracker

    cond do
      is_nil(tracker.api_key) ->
        {:error, :missing_github_token}

      is_nil(tracker.repo) ->
        {:error, :missing_github_repo}

      is_nil(tracker.project_number) ->
        {:error, :missing_github_project_number}

      true ->
        case String.split(tracker.repo, "/", parts: 2) do
          [owner, repo_name] -> {:ok, {owner, repo_name, tracker.project_number}}
          _ -> {:error, {:invalid_github_repo, tracker.repo}}
        end
    end
  end

  defp github_headers do
    case Config.settings!().tracker.api_key do
      nil ->
        {:error, :missing_github_token}

      token ->
        {:ok,
         [
           {"Authorization", "Bearer #{token}"},
           {"Content-Type", "application/json"}
         ]}
    end
  end

  defp post_request(payload, headers) do
    Req.post(Config.settings!().tracker.endpoint,
      headers: headers,
      json: payload,
      connect_options: [timeout: 30_000]
    )
  end
end

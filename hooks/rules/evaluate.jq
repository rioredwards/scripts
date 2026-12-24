  def patchstrip:
    if type == "string" then
      split("\n") | map(select(startswith("-") or startswith(" ") or startswith("*** ") or startswith("@@") | not)) | join("\n")
    elif type == "array" then map(patchstrip)
    else . end;
  def patchtext:
    if type == "string" then .
    elif type == "array" then map(select(type == "string")) | join("\n")
    elif type == "object" then (.command // .input // .patch // .cmd // "") | patchtext
    else "" end;

  def absolute_from($cwd):
    ($cwd + "/" + . | split("/"))
    | reduce .[] as $part ([];
        if $part == "" or $part == "." then .
        elif $part == ".." then .[:-1]
        else . + [$part] end)
    | "/" + join("/");

. as $payload
| (if $test_mode then (.tool_name // "") else $tool_override end) as $tool
| (if $kind != "tool" then "" elif $input_override != "" then $input_override else try ($payload.tool_input | if ($tool | test("(^|[._])apply_patch$")) then patchtext | patchstrip
  elif type == "object" then (.command // .cmd // (del(.file_path, .notebook_path) | tostring))
  else (. // "" | tostring) end | if type == "string" then . else tostring end | sub("\n+$"; "")) catch "" end) as $input
| (if $kind != "tool" then "" else try ($payload.tool_input | if $tool == "Edit" and type == "object" then del(.old_string)
  elif $tool == "MultiEdit" and type == "object" then del(.edits[]?.old_string)
  elif ($tool | test("(^|[._])apply_patch$")) then patchtext | patchstrip
  else . end | if . == null then "" elif type == "string" then . else tostring end | sub("\n+$"; "")) catch "" end) as $content
| (if $kind != "tool" then [] else try [ if ($tool | test("(^|[._])apply_patch$")) then
      ($payload.tool_input | patchtext | split("\n")[]
       | capture("^\\*\\*\\* (?:Add File|Update File|Delete File|Move to): (?<p>.+?)\\s*$")? | .p)
    elif ($tool | test("^(Edit|Write|MultiEdit|NotebookEdit)$")) then
      ($payload.tool_input | objects | (.file_path // .notebook_path) | strings | select(. != ""))
    else empty end ] catch [] end) as $reported_paths
| (if ($payload.cwd | type) == "string" and ($payload.cwd | startswith("/")) then
    $reported_paths + [$reported_paths[] | select(startswith("/") | not) | absolute_from($payload.cwd)]
  else $reported_paths end) as $paths
| (if $test_mode then ($payload.last_assistant_message // "" | if type == "string" then . else tostring end | sub("\n+$"; "")) else $response_text end) as $text
| (if $test_mode then $payload._rules_test_env else env end) as $effective_env
| (  def m($re; $subject):
    if (($re // "") == "") then true else ($subject | test($re)) end;

  # `match.path` matches when any path this call writes matches.
  def mp($re): if (($re // "") == "") then true else any($paths[]; test($re)) end;

  def subject($r): if $kind != "tool" then $text
    elif $r.match.content != null then $content
    elif $r.match.path != null then ($paths | join("\n"))
    else $input end;

  def regex_hit($r):
    (if $kind == "tool"
     then m($r.match.tool; $tool) and mp($r.match.path) and m($r.match.input; $input) and m($r.match.content; $content)
     else m($r.match.text; $text) end)
    and (($r.unless // "") == "" or (subject($r) | test($r.unless) | not));

  def pr_body_hit($rule):
    ($pr_body.body // "") as $body
    | if $rule == "unreadable" then $pr_body.file_missing == true and $pr_body.long_ok != true
      elif $rule == "over_cap" then
        $pr_body.long_ok != true and ([$body | scan("\\S+")] | length) > 200
      elif $rule == "missing_table" then
        $pr_body.live_table != true and
        (($body | test("\\A[[:space:]]*(?:_under `[^`\\n]+`_[[:space:]]+)?\\|[ \\t]*Subsystem[ \\t]*\\|[^\\n]*\\n\\|(?:[ \\t]*:?-+:?[ \\t]*\\|)+[ \\t]*\\r?\\n\\|[^\\n|]+\\|")) or
         ($body | test("\\A[ \\t]*[^\\n?]*\\?(?:[ \\t]*\\*\\*)?[ \\t]*\\r?\\n(?:[ \\t]*\\r?\\n)*(?:_under `[^`\\n]+`_[[:space:]]+)?\\|[ \\t]*Subsystem[ \\t]*\\|[^\\n]*\\n\\|(?:[ \\t]*:?-+:?[ \\t]*\\|)+[ \\t]*\\r?\\n\\|[^\\n|]+\\|")) | not)
      else false end;

  def hit($r):
    if $kind == "tool" and $r.pr_body != null and $pr_body != null
    then ($pr_body | length) > 0 and pr_body_hit($r.pr_body)
    else regex_hit($r) end;

  # a knob value as hooks see it: this session, else machine, else its default
  def knob($n): first($knobs[] | select(.name == $n)) as $k
    | ($effective_env[$k.key] // "") | if . == "" then ($k.default // "") else . end;

  [ ($cfg[0].rules | if type == "array" and length > 0 then .[] else error("rules.json has no rules") end)
    | select(.on == $kind)
    | select(.when == null or (knob(.when.knob) as $v | .when.in | index($v)) != null)
    | select(($limited | not) or .scope == "all")
    | select(. as $r | $kind != "tool" or $r.do != "remind" or (($seen | split("\n") | index($r.id)) == null))
    | select(. as $r | try hit($r) catch error("rule \($r.id): \(.)")) ] as $fired
  | ($fired | map(select(.do == "deny")))   as $denies
  | if ($fired | length) == 0 then "none\t\t"
    elif ($denies | length) > 0 and $kind == "tool"
      then "deny\t" + ($denies[0].id) + "\t" + ($denies[0].text)
    else "remind\t"
      + ($fired | map(.id) | join(","))  + "\t"
      + ($fired | map(.text) | join(" "))
    end
)

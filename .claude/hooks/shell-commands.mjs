// Reads a shell command for the Claude Code hooks beside this file: which programs it starts, and what a `gh pr create` or `gh pr edit` in it names.

/** Splits a shell command into its simple commands, those inside `( )`, `$( )` and backticks too, each a list of words. A word that the shell builds (`$TITLE`, `$(…)`) is `null`, because only the shell knows its value. Comments and the text of a heredoc are no commands. */
function simpleCommands(source) {
  const commands = [];
  let i = 0;

  // Reads up to `end`, the character that closes this level, or to the end of the text.
  function readLevel(end) {
    let words = [];
    let word;
    let built = false;
    let heredocs = [];
    const add = (text) => {
      word = (word ?? "") + text;
    };
    const endWord = () => {
      // `X=$Y` before a command still reads as an assignment.
      const known = !built || /^[A-Za-z_]\w*=/.test(word);
      if (word !== undefined) words.push(known ? word : null);
      word = undefined;
      built = false;
    };
    const endCommand = () => {
      endWord();
      if (words.length > 0) commands.push(words);
      words = [];
    };
    // `$(…)` or a backtick at `i`: its commands are read, and its value is unknown.
    const substitution = () => {
      const close = source[i] === "`" ? "`" : ")";
      i += close === ")" ? 2 : 1;
      readLevel(close);
      add("");
      built = true;
    };
    const startsSubstitution = () => source[i] === "`" || source.startsWith("$(", i);

    while (i < source.length) {
      const c = source[i];
      if (c === end) {
        i++;
        break;
      }
      if (startsSubstitution()) {
        substitution();
      } else if (c === "'") {
        const close = source.indexOf("'", i + 1);
        const stop = close === -1 ? source.length : close;
        add(source.slice(i + 1, stop));
        i = stop + 1;
      } else if (c === '"') {
        add("");
        i++;
        while (i < source.length && source[i] !== '"') {
          if (startsSubstitution()) {
            substitution();
          } else if (source[i] === "\\" && '$`"\\'.includes(source[i + 1])) {
            add(source[i + 1]);
            i += 2;
          } else {
            if (source[i] === "$") built = true;
            add(source[i++]);
          }
        }
        i++;
      } else if (c === "\\") {
        // A backslash before a line's end joins the two lines.
        if (source[i + 1] !== "\n") add(source[i + 1] ?? "");
        i += 2;
      } else if (c === "#" && word === undefined) {
        while (i < source.length && source[i] !== "\n") i++;
      } else if (source.startsWith("<<<", i)) {
        endWord();
        i += 3;
      } else if (source.startsWith("<<", i)) {
        endWord();
        const [text, tabs, , delimiter] = source
          .slice(i)
          .match(/^<<(-?)[ \t]*(['"\\]?)([^\s'";&|()<>]*)\2?/);
        heredocs.push({ delimiter, tabs: tabs === "-" });
        i += text.length;
      } else if (c === "\n") {
        endCommand();
        i++;
        for (const { delimiter, tabs } of heredocs) {
          while (i < source.length) {
            const lineEnd = source.indexOf("\n", i);
            const stop = lineEnd === -1 ? source.length : lineEnd;
            const line = source.slice(i, stop);
            i = stop + 1;
            if ((tabs ? line.replace(/^\t+/, "") : line) === delimiter) break;
          }
        }
        heredocs = [];
      } else if (c === " " || c === "\t") {
        endWord();
        i++;
      } else if (c === "(") {
        endCommand();
        i++;
        readLevel(")");
      } else if (";&|)".includes(c)) {
        endCommand();
        i++;
      } else {
        if (c === "$") built = true;
        add(c);
        i++;
      }
    }
    endCommand();
  }

  readLevel();
  return commands;
}

// Words that can stand before a command's own name.
const BEFORE_A_COMMAND = new Set(
  "if then elif else while until do ! { env command time exec".split(" "),
);

/** The programs a shell command starts, in order, each with its arguments; an argument that the shell builds is `null`. */
export function programsIn(command) {
  return simpleCommands(command).map((words) => {
    const start = words.findIndex(
      (word) => word === null || !(BEFORE_A_COMMAND.has(word) || /^[A-Za-z_]\w*=/.test(word)),
    );
    const [path, ...args] = words.slice(start);
    return { program: path?.split("/").at(-1), args };
  });
}

const FLAGS = {
  "--title": "title",
  "-t": "title",
  "--repo": "repo",
  "-R": "repo",
  "--base": "base",
  "-B": "base",
  "--body-file": "bodyFile",
  "-F": "bodyFile",
};

/** The `action` of a `gh pr create` or `gh pr edit`, with the `title`, `repo`, `base` and `bodyFile` it names; nothing for any other program. */
export function pullRequestCall({ program, args }) {
  if (program !== "gh") return undefined;
  const rest = [...args];
  const names = [];
  const found = {};
  while (rest.length > 0) {
    const word = rest.shift();
    // `--title x`, `--title=x`, `-t x`, `-t=x` and `-tx`.
    const [, flag, value] =
      word?.match(/^(--(?:title|repo|base|body-file)(?==|$)|-[tRBF])=?(.*)$/s) ?? [];
    if (!flag) names.push(word);
    // gh takes the last value of a flag given twice.
    else found[FLAGS[flag]] = word === flag ? rest.shift() : value;
  }
  const [group, action] = names;
  return group === "pr" && ["create", "edit"].includes(action) ? { action, ...found } : undefined;
}

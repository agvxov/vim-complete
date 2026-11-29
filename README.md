# Vim-completion

> Live completions from a server, without LSP

This repository is an alternative to mainstream LSPs for Vim.

## The problem with LSP

There are two components to an LSP:
1. the protocol between the server and the editor
2. the background work the server performs

Conventionally, both are over complicated.

The LSP protocol is defined by
[Microsoft](https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/).
That alone should be enough reason to be concerned, but it gets worse.
Its JSON with HTTP headers.
Both of these are clearly off-the-shelf components
that presumably has been choosen to roll out a prototype quickly.
HTTP headers are total overkill, but they work, whatever.
JSON on the otherhand has the main selling point that its flexible
and allows for eventual correctness.
Those are the exact properties you don't want in your standard.
If the data changes, both the server and the client must change,
making the life-cycle of client plugins a nightmare.

> [!CAUTION]
> Unsurprisingly protocol spec comes out at roughly 50'000 words!

## My solution

Vim-complete uses a much simpler protocol, "[SWP](documentation/swp.md)".

The SWP worker that vim-complete uses focuses on nothing but symbol completion
and uses ctags in the background.

## Installation

Requirements:
* [asyncomplete.vim](https://github.com/prabirshrestha/asyncomplete.vim)
* ctags (tested with Universal Ctags)
* Tcl
* Tcl-thread
* Tcl-unix-sockets

Vim Asyncomplete sources must be enabled explicitly, use this:
```vim
" Register the source
call asyncomplete#register_source(asyncomplete#sources#vim_complete_swp#get_source_options({
    \ 'name': 'vim-complete-swp',
    \ 'allowlist': ['*'],
    \ 'completor': function('asyncomplete#sources#vim_complete_swp#completor'),
    \ }))
```

## Troubleshooting

Check plugin health:
```vim
:VimCompleteSwpStatus
```

The following command produces no output and does not return ideally;
otherwise may reveal broken dependencies:
```bash
bash -c 'bin/swp-completion-server.tcl $BASHPID /dev/null'
```

"""Skills over MCP (io.modelcontextprotocol/skills, SEP-2640): playbooks shipped with the connector.

Each skill is a directory under skills/ with a SKILL.md. Every file is served as a skill:// resource, and
skills/list and skills/get return each skill's frontmatter and a complete manifest with sha256 digests, so a host
can verify what it loads. The files are static and the same for every account.
"""
import hashlib
from pathlib import Path
from typing import Any

from mcp.server.extension import Extension, MethodBinding, ResourceBinding
from mcp.server.mcpserver.resources import TextResource
from mcp.shared.exceptions import MCPError
from mcp_types import INVALID_PARAMS, PaginatedRequestParams, RequestParams

IDENTIFIER = 'io.modelcontextprotocol/skills'
ROOT = Path(__file__).with_name('skills')
TTL_MS = 300_000


def frontmatter(text):
    """The SKILL.md frontmatter as a dict. Ours is flat `key: value` lines, so no YAML library is needed."""
    lines = text.split('\n')
    if lines[0] != '---' or '---' not in lines[1:]:
        raise ValueError('SKILL.md must start with --- frontmatter')
    fields = {}
    for line in lines[1:lines.index('---', 1)]:
        key, _, value = line.partition(':')
        if not key.strip() or not value.strip():
            raise ValueError(f'Unsupported frontmatter line: {line!r}')
        fields[key.strip()] = value.strip()
    if not {'name', 'description'} <= fields.keys():
        raise ValueError('SKILL.md frontmatter needs name and description')
    return fields


def load(root=ROOT):
    """(skills, files): skill entries keyed by SKILL.md uri, and every file's bytes keyed by uri."""
    skills, files = {}, {}
    for skill_md in sorted(root.glob('*/SKILL.md')):
        directory = skill_md.parent
        meta = frontmatter(skill_md.read_text(encoding='utf-8'))
        if meta['name'] != directory.name:
            raise ValueError(f'{skill_md}: name must match its directory')
        resources = []
        for path in sorted(p for p in directory.rglob('*') if p.is_file()):
            uri = f'skill://{directory.name}/{path.relative_to(directory).as_posix()}'
            data = path.read_bytes()
            files[uri] = data
            resources.append({'uri': uri, 'digest': 'sha256:' + hashlib.sha256(data).hexdigest(), 'size': len(data)})
        uri = f'skill://{directory.name}/SKILL.md'
        skills[uri] = {'uri': uri, 'frontmatter': meta, 'resources': resources}
    return skills, files


class GetSkillParams(RequestParams):
    uri: str


class Skills(Extension):
    identifier = IDENTIFIER

    def __init__(self, root=ROOT):
        self.skills, self.files = load(root)

    def methods(self):
        return (MethodBinding('skills/list', PaginatedRequestParams, self.list_skills),
                MethodBinding('skills/get', GetSkillParams, self.get_skill))

    def resources(self):
        bindings = []
        for uri, data in self.files.items():
            skill = self.skills.get(uri)
            name = skill['frontmatter']['name'] if skill else uri.rsplit('/', 1)[-1]
            bindings.append(ResourceBinding(TextResource(
                uri=uri, name=name, description=skill['frontmatter']['description'] if skill else None,
                mime_type='text/markdown' if uri.endswith('.md') else 'text/plain', text=data.decode('utf-8'))))
        return bindings

    async def list_skills(self, ctx, params) -> dict[str, Any]:
        # One small, static page; a cursor never comes from us, so any cursor is past the end.
        skills = [] if params.cursor else list(self.skills.values())
        return {'resultType': 'complete', 'skills': skills, 'ttlMs': TTL_MS, 'cacheScope': 'public'}

    async def get_skill(self, ctx, params) -> dict[str, Any]:
        skill = self.skills.get(params.uri)
        if skill is None:
            raise MCPError(code=INVALID_PARAMS, message=f'Unknown skill: {params.uri}')
        return {'resultType': 'complete', 'skill': skill, 'ttlMs': TTL_MS, 'cacheScope': 'public'}


INSTRUCTIONS = ("Recap is the user's recorded conversations, recaps, people, key details and commitments. Before working with it, "
                'load the skill skill://using-recap/SKILL.md. For action items from conversations (tasks go in the '
                'user\'s own to-do tool, never in Recap), load skill://recap-task-lists/SKILL.md. If skills are unavailable, read those as resources. '
                'For what was said, run semantic_search (by meaning) and search (exact words or names) together and merge the results. '
                'To catch up on what is new since a time, call list_changes(since) instead of listing everything again. '
                'When the exact words matter, or your answer rests on a recap rather than the transcript, call play_moment '
                'and give the user its link so they can hear the moment themselves.')

// Swift Compiler Explorer - Application JavaScript

// State
let projectData = null;
let currentFile = null;
let currentSource = '';
let maxDepth = 20;
let visibleLabelTypes = new Set(['function', 'class', 'struct', 'enum', 'protocol', 'variable', 'extension', 'import', 'typealias']);
let searchQuery = '';
let compilerOutputs = {};

// DOM elements
const pathInput = document.getElementById('pathInput');
const parseBtn = document.getElementById('parseBtn');
const browseZone = document.getElementById('browseZone');
const folderInput = document.getElementById('folderInput');
const codeInput = document.getElementById('codeInput');
const compileBtn = document.getElementById('compileBtn');
const fileList = document.getElementById('fileList');
const treeView = document.getElementById('treeView');
const sourceView = document.getElementById('sourceView');
const stats = document.getElementById('stats');
const searchInput = document.getElementById('searchInput');
const depthSlider = document.getElementById('depthSlider');
const depthValue = document.getElementById('depthValue');
const legendItems = document.getElementById('legendItems');
const loadingIndicator = document.getElementById('loadingIndicator');
const errorMessage = document.getElementById('errorMessage');

const badgeMap = {
    'function': { icon: 'ƒ', class: 'badge-function' },
    'class': { icon: 'C', class: 'badge-class' },
    'struct': { icon: 'S', class: 'badge-struct' },
    'enum': { icon: 'E', class: 'badge-enum' },
    'protocol': { icon: 'P', class: 'badge-protocol' },
    'variable': { icon: 'v', class: 'badge-variable' },
    'extension': { icon: '+', class: 'badge-extension' },
    'import': { icon: '⬇', class: 'badge-import' },
    'typealias': { icon: 'T', class: 'badge-typealias' },
    'default': { icon: '•', class: 'badge-default' }
};

// Tab switching
document.querySelectorAll('.tab').forEach(tab => {
    tab.addEventListener('click', () => {
        const tabName = tab.dataset.tab;
        
        document.querySelectorAll('.tab').forEach(t => t.classList.remove('active'));
        document.querySelectorAll('.tab-content').forEach(c => c.classList.remove('active'));
        
        tab.classList.add('active');
        document.querySelector(`.tab-content[data-content="${tabName}"]`).classList.add('active');

        // Show/hide legend based on tab
        document.getElementById('legendPanel').style.display = 
            tabName === 'ast' ? 'block' : 'none';
    });
});

// Parse path
parseBtn.addEventListener('click', parsePath);
pathInput.addEventListener('keypress', (e) => { if (e.key === 'Enter') parsePath(); });

// Browse zone - click to open folder picker
browseZone.addEventListener('click', () => {
    folderInput.click();
});

// Handle folder selection from file input
folderInput.addEventListener('change', (e) => {
    const files = e.target.files;
    if (files.length > 0) {
        // Try to extract the common path from the selected files
        // The webkitRelativePath gives us the relative path from the selected folder
        const firstFile = files[0];
        const relativePath = firstFile.webkitRelativePath;
        if (relativePath) {
            // Extract the folder name (first part of the path)
            const folderName = relativePath.split('/')[0];
            // We can't get the full path in browser, so show a helpful message
            pathInput.value = folderName;
            pathInput.placeholder = `Selected: ${folderName} (${files.length} files) - Enter full path`;
            showError(`Selected "${folderName}" with ${files.length} files. Please enter the full path to this folder (e.g., /Users/you/path/to/${folderName})`);
        }
    }
});

// Drag and drop handling
browseZone.addEventListener('dragenter', (e) => {
    e.preventDefault();
    e.stopPropagation();
    browseZone.classList.add('drag-over');
});

browseZone.addEventListener('dragover', (e) => {
    e.preventDefault();
    e.stopPropagation();
    browseZone.classList.add('drag-over');
});

browseZone.addEventListener('dragleave', (e) => {
    e.preventDefault();
    e.stopPropagation();
    browseZone.classList.remove('drag-over');
});

browseZone.addEventListener('drop', async (e) => {
    e.preventDefault();
    e.stopPropagation();
    browseZone.classList.remove('drag-over');

    const items = e.dataTransfer.items;
    if (items && items.length > 0) {
        // Try to get the file system entry (works in modern browsers)
        const item = items[0];
        if (item.kind === 'file') {
            // Try webkitGetAsEntry for directory support
            const entry = item.webkitGetAsEntry ? item.webkitGetAsEntry() : null;
            if (entry) {
                const name = entry.name;
                pathInput.value = name;
                pathInput.placeholder = `Dropped: ${name} - Enter full path`;
                if (entry.isDirectory) {
                    showError(`Dropped folder "${name}". Please enter the full path (e.g., /Users/you/path/to/${name})`);
                } else {
                    showError(`Dropped file "${name}". Please enter the full path (e.g., /Users/you/path/to/${name})`);
                }
            } else {
                // Fallback: just get the file
                const file = item.getAsFile();
                if (file) {
                    pathInput.value = file.name;
                    showError(`Dropped "${file.name}". Please enter the full path.`);
                }
            }
        }
    }
});

// Also allow dropping on the entire path input section
const inputSection = pathInput.closest('.input-section');
inputSection.addEventListener('dragover', (e) => {
    e.preventDefault();
    browseZone.classList.add('drag-over');
});
inputSection.addEventListener('dragleave', (e) => {
    if (!inputSection.contains(e.relatedTarget)) {
        browseZone.classList.remove('drag-over');
    }
});
inputSection.addEventListener('drop', (e) => {
    // Let the browseZone handler deal with it
});

async function parsePath() {
    const path = pathInput.value.trim();
    if (!path) return;

    showLoading(true);
    hideError();

    try {
        const response = await fetch('/api/parse', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ path })
        });

        if (!response.ok) {
            const error = await response.json();
            throw new Error(error.reason || 'Failed to parse');
        }

        projectData = await response.json();
        renderFileList();
        updateStats();

        if (projectData.files?.length > 0) {
            selectFile(0);
        }
    } catch (err) {
        showError(err.message);
    } finally {
        showLoading(false);
    }
}

// Compile code
compileBtn.addEventListener('click', compileCode);

async function compileCode() {
    const source = codeInput.value.trim();
    if (!source) {
        showError('Please enter some Swift code first');
        return;
    }

    currentSource = source;
    showLoading(true);
    hideError();

    try {
        // Parse AST
        console.log('Parsing AST...');
        const astResponse = await fetch('/api/parse-source', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ source, fileName: 'input.swift' })
        });

        if (!astResponse.ok) {
            const errData = await astResponse.json().catch(() => ({}));
            throw new Error(errData.reason || 'Failed to parse AST');
        }

        const fileAST = await astResponse.json();
        console.log('AST parsed:', fileAST);
        
        projectData = {
            projectPath: 'Code Input',
            generatedAt: new Date().toISOString(),
            totalFiles: 1,
            files: [fileAST]
        };

        renderFileList();
        updateStats();
        selectFile(0);

        // Render source
        renderSourceCode(source);

        // Fetch all compiler stages in parallel
        console.log('Fetching compiler stages...');
        const stages = ['sil-raw', 'sil', 'llvm-ir', 'assembly'];
        
        for (const stage of stages) {
            try {
                console.log(`Fetching ${stage}...`);
                const response = await fetch('/api/compile-stage', {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({ source, stage })
                });
                
                const result = await response.json();
                console.log(`${stage} result:`, result);
                
                compilerOutputs[stage] = result;
                renderCompilerOutput(stage, result);
            } catch (stageErr) {
                console.error(`Error fetching ${stage}:`, stageErr);
                compilerOutputs[stage] = { 
                    success: false, 
                    error: stageErr.message,
                    output: '' 
                };
                renderCompilerOutput(stage, compilerOutputs[stage]);
            }
        }

    } catch (err) {
        console.error('Compile error:', err);
        showError(err.message);
    } finally {
        showLoading(false);
    }
}

function renderSourceCode(source) {
    const lines = source.split('\n');
    let html = '';
    
    lines.forEach((line, i) => {
        const highlighted = highlightSwift(escapeHtml(line));
        html += `<div class="line"><span class="line-number">${i + 1}</span><span class="line-content">${highlighted}</span></div>`;
    });
    
    sourceView.innerHTML = html;
}

function renderCompilerOutput(stage, result) {
    const viewId = {
        'sil-raw': 'silRawView',
        'sil': 'silView',
        'llvm-ir': 'llvmView',
        'assembly': 'assemblyView'
    }[stage];

    const view = document.getElementById(viewId);
    if (!view) {
        console.error(`View not found for stage: ${stage}`);
        return;
    }
    
    if (!result) {
        view.innerHTML = `<div class="empty-state"><h2>No data</h2><p>No output received for this stage</p></div>`;
        return;
    }
    
    if (!result.success) {
        const errorMsg = result.error || 'Compilation failed';
        view.innerHTML = `<div style="padding: 20px;"><div class="error-message active" style="display: block; white-space: pre-wrap;">${escapeHtml(errorMsg)}</div></div>`;
        return;
    }
    
    if (!result.output || result.output.trim() === '') {
        view.innerHTML = `<div class="empty-state"><h2>Empty output</h2><p>The compiler produced no output for this stage</p></div>`;
        return;
    }

    const lines = result.output.split('\n');
    let html = '';
    
    lines.forEach((line, i) => {
        let highlighted;
        if (stage === 'assembly') {
            highlighted = highlightAssembly(escapeHtml(line));
        } else if (stage === 'llvm-ir') {
            highlighted = highlightLLVM(escapeHtml(line));
        } else {
            highlighted = highlightSIL(escapeHtml(line));
        }
        html += `<div class="line"><span class="line-number">${i + 1}</span><span class="line-content">${highlighted || '&nbsp;'}</span></div>`;
    });
    
    view.innerHTML = html;
}

// Syntax highlighting functions
function escapeHtml(text) {
    return text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function highlightSwift(line) {
    // Keywords
    line = line.replace(/\b(func|var|let|struct|class|enum|protocol|extension|import|return|if|else|guard|switch|case|default|for|while|in|where|throws|throw|try|catch|async|await|actor|some|any|init|deinit|self|Self|true|false|nil|static|private|public|internal|fileprivate|open|final|override|mutating|inout|weak|unowned|lazy)\b/g, '<span class="keyword">$1</span>');
    // Types
    line = line.replace(/\b([A-Z][A-Za-z0-9]*)\b/g, '<span class="type">$1</span>');
    // Strings
    line = line.replace(/"([^"]*)"/g, '<span class="string">"$1"</span>');
    // Comments
    line = line.replace(/(\/\/.*)$/g, '<span class="comment">$1</span>');
    // Numbers
    line = line.replace(/\b(\d+)\b/g, '<span class="number">$1</span>');
    return line;
}

function highlightSIL(line) {
    // SIL keywords
    line = line.replace(/\b(sil|sil_stage|import|func|bb\d+|cond_br|br|return|apply|partial_apply|struct|tuple|load|store|alloc_stack|dealloc_stack|debug_value|struct_extract|tuple_extract|enum|switch_enum|unreachable|strong_retain|strong_release|copy_value|destroy_value|begin_access|end_access|function_ref|class_method|witness_method|metatype)\b/g, '<span class="keyword">$1</span>');
    // Labels
    line = line.replace(/^(\s*)(bb\d+)(\(|:)/g, '$1<span class="label">$2</span>$3');
    // Functions
    line = line.replace(/@(\$[A-Za-z0-9_$]+|[A-Za-z_][A-Za-z0-9_]*)/g, '@<span class="function">$1</span>');
    // Types
    line = line.replace(/\$([A-Za-z_*][A-Za-z0-9_*<>,\s]*)/g, '$<span class="type">$1</span>');
    // Comments
    line = line.replace(/(\/\/.*)$/g, '<span class="comment">$1</span>');
    return line;
}

function highlightLLVM(line) {
    // LLVM keywords
    line = line.replace(/\b(define|declare|call|ret|br|switch|phi|load|store|alloca|getelementptr|bitcast|icmp|add|sub|mul|fadd|fsub|fmul|and|or|xor|shl|lshr|ashr|eq|ne|slt|sgt|sle|sge|void|i\d+|float|double|ptr|label|align|nonnull|dereferenceable|noalias|nocapture|readonly|writeonly|swiftself|swifterror|target|datalayout|triple|attributes|unnamed_addr|local_unnamed_addr)\b/g, '<span class="keyword">$1</span>');
    // Labels
    line = line.replace(/^([A-Za-z_][A-Za-z0-9_.]*):/g, '<span class="label">$1</span>:');
    // Functions
    line = line.replace(/@([A-Za-z_$"][A-Za-z0-9_$"]*)/g, '@<span class="function">$1</span>');
    // Registers
    line = line.replace(/%([A-Za-z0-9_.]+)/g, '%<span class="register">$1</span>');
    // Comments
    line = line.replace(/(;.*)$/g, '<span class="comment">$1</span>');
    // Numbers
    line = line.replace(/\b(\d+)\b/g, '<span class="number">$1</span>');
    return line;
}

function highlightAssembly(line) {
    // Directives
    line = line.replace(/^(\s*\.[a-z_]+)/g, '<span class="directive">$1</span>');
    // Labels
    line = line.replace(/^(_[A-Za-z0-9_$]+):/g, '<span class="label">$1</span>:');
    line = line.replace(/^(L[A-Za-z0-9_]+):/g, '<span class="label">$1</span>:');
    // Instructions
    line = line.replace(/\b(mov|add|sub|mul|div|and|or|xor|cmp|jmp|je|jne|jl|jg|jle|jge|call|ret|push|pop|lea|test|shl|shr|sar|imul|idiv|nop|bl|blr|str|ldr|stp|ldp|adrp|b|cbz|cbnz|tbz|tbnz|subs|adds|cset|csel|orr|eor|lsl|lsr|asr|sbfx|ubfx|bfi|bfxil|madd|msub|sdiv|udiv|fmov|fadd|fsub|fmul|fdiv|fcmp|fcvt|scvtf|ucvtf|fcvtzs|fcvtzu)\b/gi, '<span class="keyword">$1</span>');
    // Registers
    line = line.replace(/\b(x\d+|w\d+|sp|lr|fp|pc|xzr|wzr|d\d+|s\d+|q\d+|v\d+|rax|rbx|rcx|rdx|rsi|rdi|rsp|rbp|r\d+|eax|ebx|ecx|edx|esi|edi|esp|ebp)\b/gi, '<span class="register">$1</span>');
    // Comments
    line = line.replace(/(;.*)$/g, '<span class="comment">$1</span>');
    line = line.replace(/(\/\/.*)$/g, '<span class="comment">$1</span>');
    // Numbers
    line = line.replace(/#(\d+)/g, '#<span class="number">$1</span>');
    line = line.replace(/\$(\d+)/g, '$<span class="number">$1</span>');
    return line;
}

function showLoading(show) {
    loadingIndicator.classList.toggle('active', show);
    parseBtn.disabled = show;
    compileBtn.disabled = show;
}

function showError(message) {
    errorMessage.textContent = message;
    errorMessage.classList.add('active');
}

function hideError() {
    errorMessage.classList.remove('active');
}

function renderFileList() {
    fileList.innerHTML = '';
    if (!projectData?.files) return;
    
    projectData.files.forEach((file, index) => {
        const item = document.createElement('div');
        item.className = 'file-item';
        item.innerHTML = `<span>📄</span><span class="file-name" title="${file.filePath}">${file.fileName}</span>`;
        item.addEventListener('click', () => selectFile(index));
        fileList.appendChild(item);
    });
}

function selectFile(index) {
    currentFile = projectData.files[index];
    
    document.querySelectorAll('.file-item').forEach((item, i) => {
        item.classList.toggle('active', i === index);
    });
    
    document.getElementById('astFileName').textContent = '🌳 ' + currentFile.fileName;
    document.getElementById('astFilePath').textContent = currentFile.filePath;
    
    renderTree();
}

function updateStats() {
    if (!projectData) {
        stats.innerHTML = 'Enter code or a path to explore';
        return;
    }
    
    let totalNodes = 0;
    projectData.files.forEach(file => { totalNodes += countNodes(file.ast); });
    
    stats.innerHTML = `<span>${projectData.totalFiles}</span> file(s)<br><span>${totalNodes.toLocaleString()}</span> AST nodes`;
}

function countNodes(node) {
    if (!node) return 0;
    let count = 1;
    if (node.children) node.children.forEach(c => { count += countNodes(c); });
    return count;
}

function renderTree() {
    if (!currentFile) return;
    treeView.innerHTML = '';
    const fragment = document.createDocumentFragment();
    renderNode(currentFile.ast, '', true, 0, fragment);
    treeView.appendChild(fragment);
    if (searchQuery) applySearch();
}

function renderNode(node, prefix, isLast, depth, container) {
    if (depth > maxDepth) return;
    
    const line = document.createElement('div');
    line.className = 'tree-line';
    line.dataset.kind = node.kind;
    line.dataset.name = node.name || '';
    line.dataset.type = node.nodeType || 'default';
    
    const hasChildren = node.children?.length > 0;
    const badge = badgeMap[node.nodeType] || badgeMap.default;
    
    let content = `<span class="tree-indent">${prefix}${isLast ? '└── ' : '├── '}</span>`;
    content += hasChildren 
        ? `<span class="tree-toggle" onclick="toggleNode(this)">▼</span>`
        : `<span class="tree-toggle"></span>`;
    content += `<span class="tree-badge ${badge.class}">${badge.icon}</span>`;
    content += `<span class="tree-kind">${node.kind}</span>`;
    
    if (node.name && visibleLabelTypes.has(node.nodeType || 'default')) {
        content += `<span class="tree-name">'${node.name}'</span>`;
    }
    
    content += `<span class="tree-location">[${node.startLine}:${node.startColumn}]</span>`;
    
    line.innerHTML = content;
    container.appendChild(line);
    
    if (hasChildren) {
        const childContainer = document.createElement('div');
        childContainer.className = 'tree-children';
        const newPrefix = prefix + (isLast ? '    ' : '│   ');
        
        node.children.forEach((child, index) => {
            renderNode(child, newPrefix, index === node.children.length - 1, depth + 1, childContainer);
        });
        
        container.appendChild(childContainer);
    }
}

// Global function for onclick handler
window.toggleNode = function(toggleEl) {
    const line = toggleEl.closest('.tree-line');
    const children = line.nextElementSibling;
    
    if (children?.classList.contains('tree-children')) {
        const isCollapsed = children.style.display === 'none';
        children.style.display = isCollapsed ? 'block' : 'none';
        toggleEl.textContent = isCollapsed ? '▼' : '▶';
    }
}

// Toolbar buttons
document.getElementById('expandAllBtn').addEventListener('click', () => {
    document.querySelectorAll('.tree-children').forEach(el => el.style.display = 'block');
    document.querySelectorAll('.tree-toggle').forEach(el => { if (el.textContent) el.textContent = '▼'; });
});

document.getElementById('collapseAllBtn').addEventListener('click', () => {
    document.querySelectorAll('.tree-children').forEach(el => el.style.display = 'none');
    document.querySelectorAll('.tree-toggle').forEach(el => { if (el.textContent) el.textContent = '▶'; });
});

document.getElementById('copyAstBtn').addEventListener('click', () => {
    if (!currentFile) return;
    const text = generateTextTree(currentFile.ast, '', true, 0);
    navigator.clipboard.writeText(`📄 ${currentFile.fileName}\n${text}`);
});

document.getElementById('copySilRawBtn')?.addEventListener('click', () => {
    if (compilerOutputs['sil-raw']?.output) navigator.clipboard.writeText(compilerOutputs['sil-raw'].output);
});

document.getElementById('copySilBtn')?.addEventListener('click', () => {
    if (compilerOutputs['sil']?.output) navigator.clipboard.writeText(compilerOutputs['sil'].output);
});

document.getElementById('copyLlvmBtn')?.addEventListener('click', () => {
    if (compilerOutputs['llvm-ir']?.output) navigator.clipboard.writeText(compilerOutputs['llvm-ir'].output);
});

document.getElementById('copyAsmBtn')?.addEventListener('click', () => {
    if (compilerOutputs['assembly']?.output) navigator.clipboard.writeText(compilerOutputs['assembly'].output);
});

function generateTextTree(node, prefix, isLast, depth) {
    if (depth > maxDepth) return '';
    const badge = badgeMap[node.nodeType] || badgeMap.default;
    let line = `${prefix}${isLast ? '└── ' : '├── '}[${badge.icon}] ${node.kind}`;
    if (node.name) line += ` '${node.name}'`;
    line += ` [${node.startLine}:${node.startColumn}]\n`;
    
    if (node.children) {
        const newPrefix = prefix + (isLast ? '    ' : '│   ');
        node.children.forEach((child, index) => {
            line += generateTextTree(child, newPrefix, index === node.children.length - 1, depth + 1);
        });
    }
    return line;
}

// Search
searchInput.addEventListener('input', (e) => {
    searchQuery = e.target.value.toLowerCase();
    applySearch();
});

function applySearch() {
    document.querySelectorAll('.tree-line').forEach(line => {
        const kind = line.dataset.kind.toLowerCase();
        const name = line.dataset.name.toLowerCase();
        
        if (searchQuery && (kind.includes(searchQuery) || name.includes(searchQuery))) {
            line.classList.add('highlighted');
            let parent = line.parentElement;
            while (parent) {
                if (parent.classList?.contains('tree-children')) {
                    parent.style.display = 'block';
                    const prev = parent.previousElementSibling;
                    if (prev) {
                        const toggle = prev.querySelector('.tree-toggle');
                        if (toggle?.textContent) toggle.textContent = '▼';
                    }
                }
                parent = parent.parentElement;
            }
        } else {
            line.classList.remove('highlighted');
        }
    });
}

// Depth slider
depthSlider.addEventListener('input', (e) => {
    maxDepth = parseInt(e.target.value);
    depthValue.textContent = maxDepth;
    if (currentFile) renderTree();
});

// Legend
legendItems.querySelectorAll('.legend-item').forEach(item => {
    const type = item.dataset.type;
    
    item.addEventListener('click', () => {
        if (visibleLabelTypes.has(type)) {
            visibleLabelTypes.delete(type);
            item.classList.remove('active');
        } else {
            visibleLabelTypes.add(type);
            item.classList.add('active');
        }
        
        document.querySelectorAll('.tree-line').forEach(line => {
            const nodeType = line.dataset.type;
            const nameEl = line.querySelector('.tree-name');
            if (nameEl) {
                nameEl.style.display = visibleLabelTypes.has(nodeType) ? 'inline' : 'none';
            }
        });
    });
});

// Initialize with hidden legend (shown only on AST tab)
document.getElementById('legendPanel').style.display = 'none';


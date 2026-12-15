/* ========================================================
   ApoloWeb - Pedidos do ERP em orcamento (F7)

   Lista os pedidos na posicao 'O' (3185, Venda Assistida, 3085 e orcamentos
   do PDV) direto do ERP e carrega o escolhido como venda. O Delphi consulta o
   Oracle em segundo plano: as respostas chegam por push ('pedidosERP' e
   'pedidoCarregado', em app.js).
   ======================================================== */

const Pedidos = {
  _selectedIndex: -1,
  _results: [],
  _seq: 0,              // descarta resposta de busca que chegou atrasada
  _pendente: false,     // texto digitado e ainda nao pesquisado
  _carregando: false,

  init() {
    const busca = document.getElementById('search-pedido');

    // Digitou: a lista na tela ja nao vale. Sem isto, numero + Enter rapido
    // carregaria o pedido que estava selecionado antes
    const pesquisar = Utils.debounce(() => {
      if (this._pendente) this._pesquisar();
    }, 500);
    busca.addEventListener('input', () => {
      this._descartarLista();
      this._pendente = true;
      pesquisar();
    });

    // stopPropagation: o Enter da busca nao pode chegar ao handler global
    busca.addEventListener('keydown', (e) => {
      if (e.key === 'ArrowDown') { e.preventDefault(); this._moverSelecao(1); }
      else if (e.key === 'ArrowUp') { e.preventDefault(); this._moverSelecao(-1); }
      else if (e.key === 'Enter') {
        e.preventDefault();
        e.stopPropagation();
        if (this._pendente) this._pesquisar();
        else this._carregarSelecionado();
      }
    });

    document.getElementById('pedido-dias').addEventListener('change', () => {
      this._pesquisar();
      busca.focus();
    });

    Keyboard.register('modal_modal-pedidos', {
      'Escape': () => this.close(),
      'F5': () => this._pesquisar(),
      'Enter': () => this._carregarSelecionado()
    });
  },

  open() {
    if (POS.estado !== 'livre') {
      Toast.warning('Finalize ou cancele a venda em andamento antes de carregar um pedido');
      return;
    }
    if (this._carregando || Modal.isOpen('modal-pedidos')) return;
    Modal.open('modal-pedidos');
    const busca = document.getElementById('search-pedido');
    busca.value = '';
    this._pesquisar();
    setTimeout(() => busca.focus(), 200);
  },

  close() {
    this._descartarLista();
    this._pendente = false;
    Modal.close('modal-pedidos');
  },

  _situacao(texto, erro) {
    const el = document.getElementById('pedidos-situacao');
    el.textContent = texto || '';
    el.classList.toggle('pedidos-erro', !!erro);
  },

  _descartarLista() {
    this._seq++;
    this._results = [];
    this._selectedIndex = -1;
    document.getElementById('search-pedido-tbody').innerHTML = '';
    this._situacao('');
  },

  async _pesquisar() {
    this._descartarLista();
    this._pendente = false;
    const seq = this._seq;
    this._situacao('Consultando o ERP...');

    const resp = await Bridge.listarPedidosERP(
      document.getElementById('search-pedido').value.trim(),
      parseInt(document.getElementById('pedido-dias').value), seq);
    if (seq === this._seq && (!resp || !resp.sucesso)) {
      this._situacao((resp && resp.mensagem) || 'Falha ao consultar os pedidos', true);
    }
  },

  // Push 'pedidosERP'
  onLista(data) {
    if (data.seq !== this._seq || !Modal.isOpen('modal-pedidos')) return;
    if (!data.sucesso) {
      this._situacao(data.erro || 'Falha ao consultar os pedidos', true);
      return;
    }

    this._results = data.pedidos || [];
    const tbody = document.getElementById('search-pedido-tbody');
    tbody.innerHTML = '';

    this._results.forEach((ped, idx) => {
      const tr = document.createElement('tr');
      tr.dataset.index = idx;
      if (ped.emUso) tr.classList.add('pedido-em-uso');

      // textContent: nome e observacao sao texto livre do ERP
      const celula = (texto, classe, dica) => {
        const td = document.createElement('td');
        td.textContent = texto;
        if (classe) td.className = classe;
        if (dica) td.title = dica;
        tr.appendChild(td);
      };
      celula(ped.numped || ped.numtrans, 'pedido-num', 'Transacao ' + ped.numtrans);
      celula(ped.data);
      celula(ped.codcli + ' - ' + ped.cliente, 'pedido-cliente', ped.obs);
      celula(ped.vendedor, 'pedido-vendedor');
      celula(ped.emUso || ped.origem);
      celula(Utils.formatMoney(ped.total), 'pedido-total');

      tr.addEventListener('click', () => {
        this._selectedIndex = idx;
        this._atualizarSelecao();
      });
      tr.addEventListener('dblclick', () => this._carregarSelecionado());
      tbody.appendChild(tr);
    });

    if (this._results.length > 0) {
      this._selectedIndex = 0;
      this._atualizarSelecao();
      this._situacao(this._results.length + ' pedido(s)' +
        (this._results.length >= 200 ? ' (os 200 mais novos - refine a busca)' : '') +
        ' - Enter carrega');
    } else {
      this._situacao('Nenhum pedido em orcamento encontrado');
    }
  },

  _moverSelecao(delta) {
    if (this._results.length === 0) return;
    this._selectedIndex = Math.max(0, Math.min(this._results.length - 1, this._selectedIndex + delta));
    this._atualizarSelecao();
  },

  _atualizarSelecao() {
    const tbody = document.getElementById('search-pedido-tbody');
    tbody.querySelectorAll('tr').forEach(tr => tr.classList.remove('selected'));
    const selected = tbody.querySelector(`tr[data-index="${this._selectedIndex}"]`);
    if (selected) {
      selected.classList.add('selected');
      selected.scrollIntoView({ block: 'nearest' });
    }
  },

  async _carregarSelecionado() {
    if (this._carregando) return;
    const ped = this._results[this._selectedIndex];
    if (!ped) return;
    if (ped.emUso) {
      Toast.warning('Pedido em uso: ' + ped.emUso);
      return;
    }

    this._carregando = true;
    this.close();
    ApoloApp.showSyncOverlay('Carregando pedido...',
      'Pedido ' + (ped.numped || ped.numtrans) + ' - ' + ped.cliente);

    let resp = null;
    try {
      resp = await Bridge.carregarPedidoERP(ped.numtrans);
    } catch (err) {
      Toast.error(err.message);
    }
    // Aceito: o desfecho chega no 'pedidoCarregado'
    if (!resp || !resp.sucesso) this._terminar();
  },

  _terminar() {
    this._carregando = false;
    ApoloApp.hideSyncOverlay();
  },

  // Push 'pedidoCarregado'
  async onCarregado(data) {
    this._terminar();
    if (!data.sucesso) {
      Toast.error(data.erro || 'Pedido nao carregado');
      POS.voltarBarcode();
      return;
    }

    const d = data.dados;
    await POS.abrirVendaDePedido(d);
    Toast.success('Pedido ' + (d.numped || d.numtrans) + ' carregado: ' + d.qtdItens + ' item(ns)');
    if (Math.abs(d.total - d.totalPedido) >= 0.01) {
      Toast.warning('Total no caixa ' + Utils.formatCurrency(d.total) +
        ' diferente do pedido ' + Utils.formatCurrency(d.totalPedido) + '. Confira antes de receber.');
    }
    if (d.desconto > 0) {
      Toast.info('Desconto do pedido: ' + Utils.formatCurrency(d.desconto));
    }
    if (d.obs) Toast.info('Obs. do pedido: ' + d.obs);
  }
};

unit uPedidosERP;

{ ============================================================================
  Pedidos do ERP em orcamento (MSNF.POSICAO = 'O'; o orcamento do proprio PDV
  tambem em 'L', ver SQL_EM_ORCAMENTO) faturados no PDV (F7).

  Le direto do Oracle os pedidos gravados pela 3185, Venda Assistida, 3085 e os
  orcamentos do proprio PDV. Carregar um pedido o RESERVA em MSAPOLO_PEDIDO: um
  pedido, um caixa. No envio da venda a reserva passa a 'F' (uSincronizacao) e
  a MSAPOLO_GERAR_NF fatura o proprio pedido. Venda cancelada libera a reserva.

  Objetos da retaguarda: docs\msapolo_pedido.sql.

  Tudo aqui roda em thread, com conexao Oracle propria: nada de SQLite nem de
  tela. Erro para o operador sai como EPedidoERP, com o texto pronto.
  ============================================================================ }

interface

uses
  System.SysUtils, System.JSON, Data.DB, Uni;

type
  EPedidoERP = class(Exception);

  TItemPedidoERP = record
    CodProd: Int64;
    CodBarra: string;
    Descricao: string;
    Qt: Double;
    QtUnit: Double;
    PUnit: Double;
    PTabela: Double;
  end;

  TPedidoERP = record
    NumTrans: Int64;
    NumPed: Int64;
    CodCli: Integer;
    NomeCliente: string;
    CpfCnpj: string;
    CodVendedor: Integer;
    NomeVendedor: string;
    CodCob: string;
    Obs: string;
    // Desconto no subtotal (orcamento do PDV com F3): VLTOTAL menor que os itens
    Desconto: Double;
    // Frete + outras despesas, e o que o VLTOTAL tiver acima dos itens
    Acrescimo: Double;
    // O que o cliente paga: VLTOTAL + frete + outras despesas (a 3185 so soma
    // o frete no VLTOTAL ao faturar)
    VlTotal: Double;
    Itens: TArray<TItemPedidoERP>;
  end;

/// Conexao propria para a thread, a partir dos dados da conexao da tela
function CriarConexaoPedidos(const AConnectString, AOpcoes: string): TUniConnection;

/// Pedidos em orcamento da filial. AFiltro: numero do pedido/transacao (ai o
/// periodo nao conta) ou parte do nome do cliente. No maximo 200, mais novos
/// primeiro. Quem chama libera o array.
function ListarPedidosERP(AConn: TUniConnection; const ACodFilial, AFiltro: string;
  ANumCaixa, ADias: Integer): TJSONArray;

/// Confere, reserva para o caixa e devolve o pedido com os itens. Commita a
/// reserva. Levanta EPedidoERP quando o pedido nao pode ser faturado no PDV.
function ReservarPedidoERP(AConn: TUniConnection; const ACodFilial: string;
  ANumCaixa, AMatricula: Integer; ANumTrans: Int64): TPedidoERP;

/// Devolve o pedido reservado por este caixa que nao virou venda. Commita.
procedure LiberarPedidoERP(AConn: TUniConnection; const ACodFilial: string;
  ANumCaixa: Integer; ANumTrans: Int64);

/// Amarra a venda enviada ao pedido (reserva 'A' -> 'F'). NAO commita: roda na
/// transacao do envio da venda.
procedure VincularVendaAoPedidoERP(AConn: TUniConnection; const ACodFilial: string;
  ANumCaixa, AMatricula, ANumCupom: Integer; ANumTrans, ANumTransVenda: Int64);

/// Mensagem para o operador: a do EPedidoERP, ou a do Oracle traduzida
function MensagemErroPedido(E: Exception): string;

implementation

uses
  System.StrUtils, System.Math, System.Generics.Collections;

const
  MSG_SEM_SUPORTE =
    'A retaguarda ainda nao esta preparada para faturar pedidos no PDV. ' +
    'Rode o script msapolo_pedido.sql no banco do ERP.';

  MAX_PEDIDOS = 200;

  // Venda com financeiro e fiscal: fica de fora transferencia, bonificacao,
  // remessa e o que e' so gerencial (status G). Orcamento do proprio PDV
  // (rotina 8002) e' venda de qualquer jeito: na FERNANDES uma trigger da MSNF
  // o grava como SM (simples faturamento, gerencial), e ele tem de aparecer.
  SQL_OPERACAO_VENDA =
    '(n.codrotinalanc = 8002 OR ' +
    'EXISTS (SELECT 1 FROM mstipodoc t WHERE t.codoper = n.codoper ' +
    'AND t.oper = ''S'' AND NVL(t.faturamento, ''N'') = ''S'' ' +
    'AND NVL(t.bonificado, ''N'') <> ''S'' AND NVL(t.status, ''A'') <> ''G''))';

  // Em orcamento: posicao 'O'. O orcamento do PDV (rotina 8002) tambem vale
  // em 'L': a trigger da FERNANDES o libera na gravacao. Pedido liberado de
  // outra origem ja esta indo para carregamento e fica de fora.
  SQL_EM_ORCAMENTO =
    '(n.posicao = ''O'' OR (n.posicao = ''L'' AND n.codrotinalanc = 8002))';

  // Reserva que ainda vale: em uso num caixa, ou venda enviada que nao foi
  // cancelada antes de virar nota
  SQL_RESERVA_VALIDA =
    '(r.status = ''A'' OR NOT EXISTS (SELECT 1 FROM msapolo_venda v ' +
    'WHERE v.numtrans = r.numtrans_pdv AND v.codoper = ''C'' ' +
    'AND v.numtrans_erp IS NULL))';

function MensagemErroPedido(E: Exception): string;
begin
  if E is EPedidoERP then
    Result := E.Message
  else if Pos('ORA-00942', E.Message) > 0 then
    Result := MSG_SEM_SUPORTE
  else if (Pos('ORA-00054', E.Message) > 0) or (Pos('ORA-30006', E.Message) > 0) then
    Result := 'O pedido esta sendo alterado na retaguarda neste momento. ' +
      'Aguarde e tente de novo.'
  else
    Result := 'Nao foi possivel acessar os pedidos no ERP: ' + E.Message;
end;

function CriarConexaoPedidos(const AConnectString, AOpcoes: string): TUniConnection;
begin
  if Trim(AConnectString) = '' then
    raise EPedidoERP.Create('Conexao com o ERP nao configurada');

  Result := TUniConnection.Create(nil);
  try
    Result.ConnectString := AConnectString;
    Result.SpecificOptions.Text := AOpcoes;
    Result.LoginPrompt := False;
    Result.Connect;
  except
    Result.Free;
    raise;
  end;
end;

// So digitos e cabe num Int64
function EhNumero(const ATexto: string): Boolean;
var
  C: Char;
begin
  Result := (ATexto <> '') and (Length(ATexto) <= 15);
  if Result then
    for C in ATexto do
      if not CharInSet(C, ['0'..'9']) then
        Exit(False);
end;

// So digitos; vazio quando nao e' CPF/CNPJ que a NFC-e aceite (consumidor final
// costuma ter 000... no cadastro)
function CpfCnpjUtil(const ATexto: string): string;
var
  C: Char;
begin
  Result := '';
  for C in ATexto do
    if CharInSet(C, ['0'..'9']) then
      Result := Result + C;
  if not (Length(Result) in [11, 14]) or
     (Result = StringOfChar(Result[1], Length(Result))) then
    Result := '';
end;

function Contar(AConn: TUniConnection; const ASQL: string): Integer;
var
  LQ: TUniQuery;
begin
  LQ := TUniQuery.Create(nil);
  try
    LQ.Connection := AConn;
    LQ.SQL.Text := ASQL;
    LQ.Open;
    Result := LQ.Fields[0].AsInteger;
  finally
    LQ.Free;
  end;
end;

{ Sem a MSAPOLO_GERAR_NF chamando a MSAPOLO_GRAVAR_NF, a venda viraria outra
  transacao e o pedido ficaria aberto, para ser faturado de novo na 3185. }
procedure ExigirSuporteRetaguarda(AConn: TUniConnection);
begin
  if Contar(AConn,
       'SELECT COUNT(*) FROM user_source WHERE name = ''MSAPOLO_GERAR_NF'' ' +
       'AND UPPER(text) LIKE ''%MSAPOLO_GRAVAR_NF%''') = 0 then
    raise EPedidoERP.Create(MSG_SEM_SUPORTE);
  if Contar(AConn,
       'SELECT COUNT(*) FROM user_tables WHERE table_name = ''MSAPOLO_PEDIDO''') = 0 then
    raise EPedidoERP.Create(MSG_SEM_SUPORTE);
end;

function OrigemPedido(ACodRotina: Integer): string;
begin
  case ACodRotina of
    3185: Result := 'Pedido (3185)';
    3085: Result := 'Pedido (3085)';
    8002: Result := 'PDV';
  else
    if ACodRotina > 0 then
      Result := 'Rotina ' + IntToStr(ACodRotina)
    else
      Result := '';
  end;
end;

function ListarPedidosERP(AConn: TUniConnection; const ACodFilial, AFiltro: string;
  ANumCaixa, ADias: Integer): TJSONArray;
var
  LQ: TUniQuery;
  LFiltro, LWhere: string;
  LObj: TJSONObject;
  LNumero: Boolean;
begin
  ExigirSuporteRetaguarda(AConn);

  LFiltro := Trim(AFiltro);
  LNumero := EhNumero(LFiltro);
  if LNumero then
    LWhere := 'AND (n.numped = :numero OR n.numtrans = :numero) '
  else
  begin
    LWhere := 'AND n.dthora >= TRUNC(SYSDATE) - :dias ';
    if LFiltro <> '' then
      LWhere := LWhere + 'AND UPPER(c.nome) LIKE ''%'' || UPPER(:nome) || ''%'' ';
  end;

  Result := TJSONArray.Create;
  try
    LQ := TUniQuery.Create(nil);
    try
      LQ.Connection := AConn;
      LQ.SQL.Text :=
        'SELECT * FROM (' +
        'SELECT n.numtrans, n.numped, n.dthora, n.codcli, c.nome, ' +
        'n.vltotal + NVL(n.vlfrete, 0) + NVL(n.vloutrasdesp, 0) vltotal, ' +
        'n.codrotinalanc, n.codcob, n.obs, n.codvendedor, ' +
        '(SELECT MAX(f.nome) FROM msfunc f WHERE f.matricula = n.codvendedor) vendedor, ' +
        'r.status, r.numcaixa, r.numcupom ' +
        'FROM msnf n ' +
        'LEFT JOIN mscliente c ON c.codcli = n.codcli ' +
        'LEFT JOIN msapolo_pedido r ON r.numtrans = n.numtrans ' +
        'WHERE ' + SQL_EM_ORCAMENTO + ' AND n.tipo = ''S'' AND n.dtcancel IS NULL ' +
        'AND LTRIM(n.codfilial, ''0'') = LTRIM(:codfilial, ''0'') ' +
        'AND NVL(n.vltotal, 0) > 0 ' +
        'AND ' + SQL_OPERACAO_VENDA + ' ' + LWhere +
        // Venda ja enviada e' pedido faturado: a nota sai no proximo job
        'AND (r.numtrans IS NULL OR r.status = ''A'' OR NOT ' + SQL_RESERVA_VALIDA + ') ' +
        'ORDER BY n.numtrans DESC) WHERE ROWNUM <= ' + IntToStr(MAX_PEDIDOS);
      LQ.ParamByName('codfilial').AsString := ACodFilial;
      if LNumero then
        LQ.ParamByName('numero').AsLargeInt := StrToInt64(LFiltro)
      else
      begin
        LQ.ParamByName('dias').AsInteger := ADias;
        if LFiltro <> '' then
          LQ.ParamByName('nome').AsString := LFiltro;
      end;
      LQ.Open;

      while not LQ.Eof do
      begin
        LObj := TJSONObject.Create;
        Result.AddElement(LObj);
        LObj.AddPair('numtrans', TJSONNumber.Create(LQ.FieldByName('numtrans').AsLargeInt));
        LObj.AddPair('numped', TJSONNumber.Create(LQ.FieldByName('numped').AsLargeInt));
        LObj.AddPair('data', FormatDateTime('dd/mm/yyyy hh:nn', LQ.FieldByName('dthora').AsDateTime));
        LObj.AddPair('codcli', TJSONNumber.Create(LQ.FieldByName('codcli').AsInteger));
        LObj.AddPair('cliente', LQ.FieldByName('nome').AsString);
        LObj.AddPair('vendedor', IfThen(LQ.FieldByName('vendedor').AsString <> '',
          LQ.FieldByName('vendedor').AsString, LQ.FieldByName('codvendedor').AsString));
        LObj.AddPair('origem', OrigemPedido(LQ.FieldByName('codrotinalanc').AsInteger));
        LObj.AddPair('obs', LQ.FieldByName('obs').AsString);
        LObj.AddPair('total', TJSONNumber.Create(LQ.FieldByName('vltotal').AsFloat));
        // Reservado por OUTRO caixa. O do proprio caixa pode ser retomado (a
        // venda que ja foi fechada aqui e' barrada na carga)
        if (LQ.FieldByName('status').AsString = 'A') and
           (LQ.FieldByName('numcaixa').AsInteger <> ANumCaixa) then
          LObj.AddPair('emUso', 'Caixa ' + LQ.FieldByName('numcaixa').AsString)
        else
          LObj.AddPair('emUso', '');
        LQ.Next;
      end;
    finally
      LQ.Free;
    end;
  except
    Result.Free;
    raise;
  end;
end;

{ Reserva dentro da transacao aberta, com a linha da MSNF travada: dois caixas
  no mesmo pedido se enfileiram nela. }
procedure GravarReserva(AConn: TUniConnection; const ACodFilial: string;
  ANumCaixa, AMatricula: Integer; ANumTrans: Int64);
var
  LQ: TUniQuery;
  LExiste: Boolean;
begin
  LQ := TUniQuery.Create(nil);
  try
    LQ.Connection := AConn;
    LQ.SQL.Text :=
      'SELECT r.codfilial, r.numcaixa, r.status, r.numcupom, ' +
      'CASE WHEN ' + SQL_RESERVA_VALIDA + ' THEN 1 ELSE 0 END valida ' +
      'FROM msapolo_pedido r WHERE r.numtrans = :numtrans';
    LQ.ParamByName('numtrans').AsLargeInt := ANumTrans;
    LQ.Open;
    LExiste := not LQ.IsEmpty;
    if LExiste and (LQ.FieldByName('valida').AsInteger = 1) then
    begin
      if LQ.FieldByName('status').AsString = 'F' then
        raise EPedidoERP.CreateFmt('Pedido ja faturado no caixa %s, cupom %s',
          [LQ.FieldByName('numcaixa').AsString, LQ.FieldByName('numcupom').AsString]);
      if (LQ.FieldByName('numcaixa').AsInteger <> ANumCaixa) or
         not SameText(LQ.FieldByName('codfilial').AsString, ACodFilial) then
        raise EPedidoERP.CreateFmt('Pedido em uso no caixa %s',
          [LQ.FieldByName('numcaixa').AsString]);
    end;
    LQ.Close;

    if LExiste then
      LQ.SQL.Text :=
        'UPDATE msapolo_pedido SET codfilial = :codfilial, numcaixa = :numcaixa, ' +
        'matricula = :matricula, status = ''A'', dthora = SYSDATE, ' +
        'numcupom = NULL, numtrans_pdv = NULL WHERE numtrans = :numtrans'
    else
      LQ.SQL.Text :=
        'INSERT INTO msapolo_pedido (numtrans, codfilial, numcaixa, matricula, status, dthora) ' +
        'VALUES (:numtrans, :codfilial, :numcaixa, :matricula, ''A'', SYSDATE)';
    LQ.ParamByName('numtrans').AsLargeInt := ANumTrans;
    LQ.ParamByName('codfilial').AsString := ACodFilial;
    LQ.ParamByName('numcaixa').AsInteger := ANumCaixa;
    LQ.ParamByName('matricula').AsInteger := AMatricula;
    LQ.Execute;
  finally
    LQ.Free;
  end;
end;

procedure LerItens(AConn: TUniConnection; var APedido: TPedidoERP);
var
  LQ: TUniQuery;
  LItem: TItemPedidoERP;
begin
  LQ := TUniQuery.Create(nil);
  try
    LQ.Connection := AConn;
    // QT na unidade vendida (a caixa de 24 conta 1, com QTUNIT 24) e PUNIT ja
    // negociado, liquido de desconto: VLPROD = QT x PUNIT
    LQ.SQL.Text :=
      'SELECT m.item, m.codprod, TRIM(m.codbarra) codbarra, p.descricao, m.qt, ' +
      'NVL(NULLIF(m.qtunit, 0), 1) qtunit, m.punit, NVL(m.ptabela, 0) ptabela, ' +
      'NVL(m.bonificado, ''N'') bonificado, NVL(m.vlst, 0) vlst, NVL(m.vlipi, 0) vlipi ' +
      'FROM msmov m LEFT JOIN msproduto p ON p.codprod = m.codprod ' +
      'WHERE m.numtrans = :numtrans AND m.dtcancel IS NULL AND NVL(m.qt, 0) > 0 ' +
      'ORDER BY m.item, m.id';
    LQ.ParamByName('numtrans').AsLargeInt := APedido.NumTrans;
    LQ.Open;
    if LQ.IsEmpty then
      raise EPedidoERP.Create('Pedido sem itens');

    while not LQ.Eof do
    begin
      LItem := Default(TItemPedidoERP);
      LItem.CodProd := LQ.FieldByName('codprod').AsLargeInt;
      LItem.CodBarra := LQ.FieldByName('codbarra').AsString;
      LItem.Descricao := LQ.FieldByName('descricao').AsString;
      LItem.Qt := LQ.FieldByName('qt').AsFloat;
      LItem.QtUnit := LQ.FieldByName('qtunit').AsFloat;
      LItem.PUnit := LQ.FieldByName('punit').AsFloat;
      LItem.PTabela := LQ.FieldByName('ptabela').AsFloat;

      // O que a NFC-e do PDV nao sabe emitir vai pela 3185
      if LQ.FieldByName('bonificado').AsString = 'S' then
        raise EPedidoERP.CreateFmt('O item %s - %s e'' bonificado (brinde). ' +
          'Fature este pedido pela 3185.',
          [LQ.FieldByName('codprod').AsString, LItem.Descricao]);
      if (LQ.FieldByName('vlst').AsFloat > 0) or (LQ.FieldByName('vlipi').AsFloat > 0) then
        raise EPedidoERP.CreateFmt('O item %s - %s tem ICMS-ST ou IPI no pedido. ' +
          'Fature este pedido pela 3185.',
          [LQ.FieldByName('codprod').AsString, LItem.Descricao]);
      if LItem.PUnit <= 0 then
        raise EPedidoERP.CreateFmt('O item %s - %s esta sem preco no pedido',
          [LQ.FieldByName('codprod').AsString, LItem.Descricao]);

      APedido.Itens := APedido.Itens + [LItem];
      LQ.Next;
    end;
  finally
    LQ.Free;
  end;
end;

function ReservarPedidoERP(AConn: TUniConnection; const ACodFilial: string;
  ANumCaixa, AMatricula: Integer; ANumTrans: Int64): TPedidoERP;
var
  LQ: TUniQuery;
  LTemConsumidor: Boolean;
  LItem: TItemPedidoERP;
  LSoma, LDif, LVlTotal: Double;
begin
  Result := Default(TPedidoERP);
  ExigirSuporteRetaguarda(AConn);

  // Nome digitado do consumidor (Venda Assistida): nem toda base tem o campo
  LTemConsumidor := Contar(AConn,
    'SELECT COUNT(*) FROM user_tab_columns WHERE table_name = ''MSNF'' ' +
    'AND column_name = ''NOME_CONSUMIDOR''') > 0;

  AConn.StartTransaction;
  try
    LQ := TUniQuery.Create(nil);
    try
      LQ.Connection := AConn;
      LQ.SQL.Text :=
        'SELECT numtrans FROM msnf WHERE numtrans = :numtrans FOR UPDATE NOWAIT';
      LQ.ParamByName('numtrans').AsLargeInt := ANumTrans;
      LQ.Open;
      if LQ.IsEmpty then
        raise EPedidoERP.Create('Pedido nao encontrado no ERP');
      LQ.Close;

      LQ.SQL.Text :=
        'SELECT n.numtrans, n.numped, n.posicao, n.dtcancel, n.codfilial, n.codcli, ' +
        'c.nome, c.cnpj, n.codvendedor, n.codcob, n.obs, n.vltotal, ' +
        'NVL(n.vlfrete, 0) + NVL(n.vloutrasdesp, 0) acrescimo, ' +
        '(SELECT MAX(f.nome) FROM msfunc f WHERE f.matricula = n.codvendedor) vendedor, ' +
        IfThen(LTemConsumidor, 'n.nome_consumidor', 'CAST(NULL AS VARCHAR2(60))') +
        ' nome_consumidor, ' +
        'CASE WHEN n.tipo = ''S'' AND ' + SQL_OPERACAO_VENDA + ' THEN 1 ELSE 0 END venda, ' +
        'CASE WHEN ' + SQL_EM_ORCAMENTO + ' THEN 1 ELSE 0 END em_orcamento ' +
        'FROM msnf n LEFT JOIN mscliente c ON c.codcli = n.codcli ' +
        'WHERE n.numtrans = :numtrans';
      LQ.ParamByName('numtrans').AsLargeInt := ANumTrans;
      LQ.Open;

      if (LQ.FieldByName('em_orcamento').AsInteger = 0) or
         not LQ.FieldByName('dtcancel').IsNull then
        raise EPedidoERP.CreateFmt('O pedido nao esta mais em orcamento (posicao %s)',
          [LQ.FieldByName('posicao').AsString]);
      if LQ.FieldByName('venda').AsInteger = 0 then
        raise EPedidoERP.Create('A operacao do pedido nao e'' de venda: fature pela 3185');
      if StrToIntDef(LQ.FieldByName('codfilial').AsString, -1) <>
         StrToIntDef(ACodFilial, -2) then
        raise EPedidoERP.CreateFmt('O pedido e'' da filial %s',
          [LQ.FieldByName('codfilial').AsString]);

      Result.NumTrans := ANumTrans;
      Result.NumPed := LQ.FieldByName('numped').AsLargeInt;
      Result.CodCli := LQ.FieldByName('codcli').AsInteger;
      Result.NomeCliente := Trim(LQ.FieldByName('nome_consumidor').AsString);
      if Result.NomeCliente = '' then
        Result.NomeCliente := Trim(LQ.FieldByName('nome').AsString);
      Result.CpfCnpj := CpfCnpjUtil(LQ.FieldByName('cnpj').AsString);
      Result.CodVendedor := LQ.FieldByName('codvendedor').AsInteger;
      Result.NomeVendedor := LQ.FieldByName('vendedor').AsString;
      Result.CodCob := LQ.FieldByName('codcob').AsString;
      Result.Obs := LQ.FieldByName('obs').AsString;
      Result.Acrescimo := RoundTo(LQ.FieldByName('acrescimo').AsFloat, -2);
      LVlTotal := RoundTo(LQ.FieldByName('vltotal').AsFloat, -2);
    finally
      LQ.Free;
    end;

    if Result.Acrescimo < 0 then
      raise EPedidoERP.Create('Pedido com frete/despesa negativos: fature pela 3185');

    LerItens(AConn, Result);

    // O total do pedido e' o preco combinado com o cliente: a diferenca para a
    // soma dos itens vira desconto no subtotal ou acrescimo
    LSoma := 0;
    for LItem in Result.Itens do
      LSoma := LSoma + RoundTo(LItem.Qt * LItem.PUnit, -2);
    Result.VlTotal := RoundTo(LVlTotal + Result.Acrescimo, -2);
    LDif := RoundTo(LVlTotal - LSoma, -2);
    if LDif < 0 then
      Result.Desconto := -LDif
    else
      Result.Acrescimo := RoundTo(Result.Acrescimo + LDif, -2);
    if Result.VlTotal <= 0 then
      raise EPedidoERP.Create('Pedido com valor zerado');

    GravarReserva(AConn, ACodFilial, ANumCaixa, AMatricula, ANumTrans);
    AConn.Commit;
  except
    AConn.Rollback;
    raise;
  end;
end;

procedure LiberarPedidoERP(AConn: TUniConnection; const ACodFilial: string;
  ANumCaixa: Integer; ANumTrans: Int64);
var
  LQ: TUniQuery;
begin
  LQ := TUniQuery.Create(nil);
  try
    LQ.Connection := AConn;
    LQ.SQL.Text :=
      'DELETE FROM msapolo_pedido WHERE numtrans = :numtrans AND status = ''A'' ' +
      'AND codfilial = :codfilial AND numcaixa = :numcaixa';
    LQ.ParamByName('numtrans').AsLargeInt := ANumTrans;
    LQ.ParamByName('codfilial').AsString := ACodFilial;
    LQ.ParamByName('numcaixa').AsInteger := ANumCaixa;
    AConn.StartTransaction;
    try
      LQ.Execute;
      AConn.Commit;
    except
      AConn.Rollback;
      raise;
    end;
  finally
    LQ.Free;
  end;
end;

procedure VincularVendaAoPedidoERP(AConn: TUniConnection; const ACodFilial: string;
  ANumCaixa, AMatricula, ANumCupom: Integer; ANumTrans, ANumTransVenda: Int64);
var
  LQ: TUniQuery;

  procedure Parametros;
  begin
    LQ.ParamByName('numtrans').AsLargeInt := ANumTrans;
    LQ.ParamByName('codfilial').AsString := ACodFilial;
    LQ.ParamByName('numcaixa').AsInteger := ANumCaixa;
    LQ.ParamByName('numcupom').AsInteger := ANumCupom;
    LQ.ParamByName('numtrans_pdv').AsLargeInt := ANumTransVenda;
  end;

begin
  LQ := TUniQuery.Create(nil);
  try
    LQ.Connection := AConn;
    // Nunca toma a reserva de outro caixa: se alguem a liberou na mao e o
    // pedido foi para outro, a venda daqui vira uma nota propria
    LQ.SQL.Text :=
      'UPDATE msapolo_pedido SET status = ''F'', dthora = SYSDATE, ' +
      'numcupom = :numcupom, numtrans_pdv = :numtrans_pdv ' +
      'WHERE numtrans = :numtrans AND codfilial = :codfilial AND numcaixa = :numcaixa ' +
      'AND (status = ''A'' OR numtrans_pdv = :numtrans_pdv)';
    Parametros;
    LQ.Execute;
    if LQ.RowsAffected > 0 then Exit;

    LQ.SQL.Text :=
      'INSERT INTO msapolo_pedido (numtrans, codfilial, numcaixa, matricula, status, ' +
      'dthora, numcupom, numtrans_pdv) ' +
      'SELECT :numtrans, :codfilial, :numcaixa, :matricula, ''F'', SYSDATE, ' +
      ':numcupom, :numtrans_pdv FROM dual ' +
      'WHERE NOT EXISTS (SELECT 1 FROM msapolo_pedido WHERE numtrans = :numtrans)';
    Parametros;
    LQ.ParamByName('matricula').AsInteger := AMatricula;
    LQ.Execute;
    if LQ.RowsAffected = 0 then
      raise EPedidoERP.CreateFmt('pedido %d esta reservado por outro caixa', [ANumTrans]);
  finally
    LQ.Free;
  end;
end;

end.

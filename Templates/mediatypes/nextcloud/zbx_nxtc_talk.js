// Based of: https://github.com/MartinixH/zabbix-media-nextcloud
// Adicione este script à pasta AlertScriptsPath do servidor zabbix

const severityText = {
    'Not classified': '❔ Not classified',
    'Information':    'ℹ️ Information',
    'Warning':        '⚠️ Warning',
    'Average':        '❗ Average',
    'High':           '⛔ High',
    'Disaster':       '🚨 Disaster'
};

var params = JSON.parse(value)
var request = new HttpRequest()
var body = {}
var response = ''

var AuthString = btoa(params.user+':'+params.password);
var url = params.serverurl + '/ocs/v2.php/apps/spreed/api/v1/chat/' + params.sendto;

// Costumiza {EVENT.SEVERITY}
params.message = params.message.replace(
    /\*\*(Not classified|Information|Warning|Average|High|Disaster)\*\*/g,
    function(match, severity) {
        return '**' + severityText[severity] + '**';
    }
);

// Monta Cabeçalhos
request.addHeader('Content-Type: application/json');
request.addHeader('Authorization: Basic '+AuthString);
request.addHeader('Accept: application/json, text/plain, */*');
request.addHeader('OCS-APIRequest: true');

// Monta Body
body.token = params.sendto;
body.message = params.message;
body.message += '\n\n';
body.message += params.mention
body.referenceId = params.eventid;

// Caso a mensagem atual seja uma atualização ou solução de um aviso anterior, responde este aviso anterior
try {
    if (params.subject.indexOf('✅') !== 0 && params.subject.indexOf('🔄') !== 0) { throw 'Not a solve or a update.'; }

    var history = JSON.parse(request.get(url + '?format=json&limit=100&lookIntoFuture=0')).ocs;

    if (!history || !history.data) { throw 'Not able to get message history.'; }

    for (var i = 0; i < history.data.length; i++) {
        if (history.data[i].referenceId != params.eventid) {continue;}
        body.replyTo = history.data[i].id;
        break;
    }
}
catch (error) {
    Zabbix.log(4, error);
}

try {
    // Envia a mensagem para o nextcloud talk
    Zabbix.log(4, '[Nextcloud Webhook] Sending request:' + JSON.stringify(body));
    response = request.post(url,
        JSON.stringify(body)
    );
    Zabbix.log(4, '[Nextcloud Webhook] Receiving response:' + response);

    // Verifica se a resposta é válida
    try {
        response = JSON.parse(response);
    }
    catch (error) {
        throw 'incorrect response. Nextcloud returned a non-JSON object.';
    }

    // Verifica os error codes para ver se deu certo
    if (response['ocs']['meta']['statuscode'] != 201) {
        throw response['ocs']['meta']['message'];
    }

    if (response['ocs']['meta']['message'] != 'OK') {
        throw 'Unknown error.';
    }

    return 'OK';
}
catch (error) {
    Zabbix.log(3, '[Nextcloud Webhook] Notification failed : ' + error);
    throw 'Nextcloud notification failed : ' + error;
}
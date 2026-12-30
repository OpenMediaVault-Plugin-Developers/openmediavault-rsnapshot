<?php
/**
 * @license   http://www.gnu.org/licenses/gpl.html GPL Version 3
 * @author    Julian Kalinowski <julakali@gmail.com>
 * @copyright Copyright (c) 2013-2014 Julian Kalinowski
 * @copyright Copyright (c) 2015-2026 openmediavault plugin developers
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <http://www.gnu.org/licenses/>.
 */
require_once('openmediavault/globals.inc');
require_once('openmediavault/functions.inc');

class OMVRpcServiceRsnapshot extends \OMV\Rpc\ServiceAbstract {
    public function getName()
    {
        return 'RSnapshot';
    }

    public function initialize()
    {
        $this->registerMethod('getList');
        $this->registerMethod('get');
        $this->registerMethod('set');
        $this->registerMethod('delete');
        $this->registerMethod('execute');
    }

    public function getList($params, $context)
    {
        // Validate the RPC caller context.
        $this->validateMethodContext($context, ['role' => OMV_ROLE_ADMINISTRATOR]);
        // Validate the parameters of the RPC service method.
        $this->validateMethodParams($params, 'rpc.common.getlist');
        // Get configuration objects.
        $db = \OMV\Config\Database::getInstance();
        $objects = $db->get('conf.service.rsnapshot.job');
        // Add additional information.
        $objectsAssoc = [];
        foreach ($objects as $objectk => &$objectv) {
            // Add the new property 'sharedfoldername'.
            $objectv->add('sourcefoldername', 'string', gettext("n/a"));
            $objectv->add('targetfoldername', 'string', gettext("n/a"));
            $sfObject = $db->get('conf.system.sharedfolder', $objectv->get('src.sharedfolderref'));
            $objectv->set('sourcefoldername', $sfObject->get('name'));
            $sfObject = $db->get('conf.system.sharedfolder', $objectv->get('dest.sharedfolderref'));
            $objectv->set('targetfoldername', $sfObject->get('name'));
            $objectv->add('running', 'boolean', file_exists(sprintf('/var/run/rsnapshot-%s.pid', $objectv->get('uuid'))));
            $objectsAssoc[] = $objectv->getAssoc();
        }
        // Filter the result.
        return $this->applyFilter($objectsAssoc, $params['start'], $params['limit'],
            $params['sortfield'], $params['sortdir']);
    }

    function get($params, $context)
    {
        // Validate the RPC caller context.
        $this->validateMethodContext($context, ['role' => OMV_ROLE_ADMINISTRATOR]);
        // Validate the parameters of the RPC service method.
        $this->validateMethodParams($params, 'rpc.common.objectuuid');
        // Get the configuration object.
        $db = \OMV\Config\Database::getInstance();
        $object = $db->get('conf.service.rsnapshot.job', $params['uuid']);
        $object->copy('src.sharedfolderref', 'srcsharedfolderref');
        $object->copy('dest.sharedfolderref', 'destsharedfolderref');
        return $object->getAssoc();
    }

    function set($params, $context)
    {
        // Validate the RPC caller context.
        $this->validateMethodContext($context, ['role' => OMV_ROLE_ADMINISTRATOR]);
        // Validate the parameters of the RPC service method.
        $this->validateMethodParams($params, 'rpc.rsnapshot.set');
        // Prepare the configuration data.
        $object = new \OMV\Config\ConfigObject('conf.service.rsnapshot.job');
        $object->setAssoc($params, TRUE, TRUE);
        $object->set('src.sharedfolderref', $params['srcsharedfolderref']);
        $object->set('dest.sharedfolderref', $params['destsharedfolderref']);
        // Set the configuration object.
        $db = \OMV\Config\Database::getInstance();
        $db->set($object);
        // Return the configuration object.
        return $object->getAssoc();
    }

    public function delete($params, $context)
    {
        // Validate the RPC caller context.
        $this->validateMethodContext($context, ['role' => OMV_ROLE_ADMINISTRATOR]);
        // Validate the parameters of the RPC service method.
        $this->validateMethodParams($params, 'rpc.common.objectuuid');
        // Delete the configuration object.
        $db = \OMV\Config\Database::getInstance();
        $object = $db->get('conf.service.rsnapshot.job', $params['uuid']);
        $db->delete($object);
        // Return the deleted configuration object.
        return $object->getAssoc();
    }

    public function execute($params, $context)
    {
        // Validate the RPC caller context.
        $this->validateMethodContext($context, ['role' => OMV_ROLE_ADMINISTRATOR]);
        // Validate the parameters of the RPC service method.
        $this->validateMethodParams($params, 'rpc.common.objectuuid');
        // Check if the module is marked as dirty. This is an indication
        // that the rsync cron script has not been created or updated
        // until now.
        if ($this->isModuleDirty('rsnapshot'))
            throw new \OMV\Config\ConfigDirtyException();
        // Get the configuration object.
        $db = \OMV\Config\Database::getInstance();
        $object = $db->get('conf.service.rsnapshot.job', $params['uuid']);
        // Determine backup level.
        // Will use the smallest backup cycle upon manual execution.
        $level = 'unknown';
        if ($object->get('hourly') != 0) {
            $level = 'hourly';
        } elseif ($object->get('daily') != 0) {
            $level = 'daily';
        } elseif ($object->get('weekly') != 0) {
            $level = 'weekly';
        } elseif ($object->get('monthly') != 0) {
            $level = 'monthly';
        } elseif ($object->get('yearly') != 0) {
            $level = 'yearly';
        }
        // Create the background process.
        return $this->execBgProc(function($bgStatusFilename, $bgOutputFilename)
            use ($params, $level) {
                $cmdArgs = [];
                $cmdArgs[] = \OMV\Environment::get('OMV_RSNAPSHOT_CRONSCRIPT',
                    '/var/lib/openmediavault/cron.d/rsnapshot');
                $cmdArgs[] = $level;
                $cmdArgs[] = $params['uuid'];
                $cmd = new \OMV\System\Process('/bin/sh', $cmdArgs);
                $cmd->setRedirect2to1();
                $cmdLine = $cmd->getCommandLine();
                if (0 !== $this->exec($cmdLine, $output, $bgOutputFilename))
                    throw new \OMV\ExecException($cmdLine, $output);
                return $output;
            }
        );
    }
}
